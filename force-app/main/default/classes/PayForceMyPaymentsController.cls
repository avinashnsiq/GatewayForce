/**
 * PayForceMyPaymentsController
 * ----------------------------
 * What one signed-in Community payer can see and ask for: the payments raised against them, and
 * a refund request on one of those.
 *
 * WHY THIS EXISTS RATHER THAN REUSING PayForceRefundController
 *   That controller is the merchant's. getRefunds returns every refund on the org and submitRefund
 *   accepts any payment id at all - correct for staff, catastrophic for a payer, who would be one
 *   guessed id away from raising a refund against somebody else's money. Every read and write here
 *   is filtered to the caller first and only then handed to the shared refund logic.
 *
 * HOW OWNERSHIP IS DECIDED, AND ITS LIMIT
 *   Payment__c records nothing about who paid - no Contact, no User, no email. The only trace of a
 *   payer anywhere in the model is Payment_Request__c.Recipient_Email__c, the address the link was
 *   sent to. So "mine" means: a link for this payment was emailed to the address on my user record.
 *
 *   That is a real rule and it is the strongest one the data supports, but it is worth saying
 *   plainly: it is an email match, not a relationship. A payer whose email changes loses sight of
 *   their history, and everyone a link was sent to can see it. A Contact lookup on Payment__c would
 *   be better, and if one is ever added this class should move to it.
 *
 *   Recipient_Email__c holds a semicolon-joined list, so SOQL narrows with LIKE and Apex then
 *   confirms an exact address. LIKE alone would match 'bob@x.com' inside 'bbob@x.com'.
 */
public with sharing class PayForceMyPaymentsController {
    private static final String PAYMENT_CAPTURED = 'Captured';
    private static final String PAYMENT_PARTIALLY_REFUNDED = 'Partially Refunded';
    private static final String PAYMENT_REFUNDED = 'Refunded';

    private static final String REFUND_SUBMITTED = 'Submitted';
    private static final String REFUND_APPROVED = 'Approved';
    private static final String REFUND_PROCESSED = 'Processed';

    private static final String NOT_YOURS_MESSAGE = 'That payment is not one of yours.';
    private static final String NO_EMAIL_MESSAGE =
        'Your user record has no email address, so there is nothing to match your payments against.';

    /** One row in the payer's own history. */
    public class MyPaymentRow {
        @AuraEnabled public Id paymentId;
        @AuraEnabled public String reference;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public Datetime paidOn;
        @AuraEnabled public String merchantName;

        /** What the payer is told, which is not the same as the raw picklist. */
        @AuraEnabled public String status;

        /** True only when a refund could actually be raised right now. */
        @AuraEnabled public Boolean canRequestRefund = false;

        /** Set when a refund already exists, so the button becomes a statement instead. */
        @AuraEnabled public String refundStatus;
        @AuraEnabled public Decimal refundedAmount;
    }

    // ------------------------------------------------------------------ reads

    /**
     * The payments this payer was sent a link for, newest first.
     *
     * @return an empty list when the caller has no email or no payments - never an error, because
     *         "you have not paid anything yet" is a normal state, not a failure.
     */
    @AuraEnabled(cacheable=true)
    public static List<MyPaymentRow> getMyPayments() {
        Set<Id> mine = myPaymentIds();
        if (mine.isEmpty()) {
            return new List<MyPaymentRow>();
        }

        // Refunds already raised, so a payment that is mid-request does not offer the button again.
        Map<Id, Refund__c> latestRefund = new Map<Id, Refund__c>();
        for (Refund__c r : [
            SELECT Id, Payment__c, Status__c, Refund_Amount__c
            FROM Refund__c
            WHERE Payment__c IN :mine
            ORDER BY CreatedDate ASC
        ]) {
            latestRefund.put(r.Payment__c, r);
        }

        List<MyPaymentRow> rows = new List<MyPaymentRow>();
        for (Payment__c p : [
            SELECT Id, Name, Amount__c, Currency__c, Status__c, Processed_Date__c,
                   Total_Refunded__c, Merchant__r.Name
            FROM Payment__c
            WHERE Id IN :mine
            ORDER BY Processed_Date__c DESC NULLS LAST, CreatedDate DESC
            LIMIT 200
        ]) {
            rows.add(describe(p, latestRefund.get(p.Id)));
        }
        return rows;
    }

    private static MyPaymentRow describe(Payment__c p, Refund__c refund) {
        MyPaymentRow row = new MyPaymentRow();
        row.paymentId = p.Id;
        row.reference = p.Name;
        row.amount = p.Amount__c;
        row.currencyCode = p.Currency__c;
        row.paidOn = p.Processed_Date__c;
        row.merchantName = (p.Merchant__r == null) ? null : p.Merchant__r.Name;
        row.refundedAmount = p.Total_Refunded__c;

        if (refund != null) {
            row.refundStatus = refund.Status__c;
        }

        /*
         * The payer's word for it, not the system's. "Partially Refunded" and "Captured" are
         * merchant vocabulary; someone who paid an invoice wants to know whether it went through
         * and whether money came back.
         */
        if (p.Status__c == PAYMENT_REFUNDED) {
            row.status = 'Refunded';
        } else if (p.Status__c == PAYMENT_PARTIALLY_REFUNDED) {
            row.status = 'Partly refunded';
        } else if (p.Status__c == PAYMENT_CAPTURED) {
            row.status = (refund != null && refund.Status__c == REFUND_SUBMITTED)
                ? 'Refund requested'
                : 'Completed';
        } else {
            row.status = p.Status__c;
        }

        /*
         * Offered only when the shared refund rules would actually accept it: captured or
         * partly refunded, nothing still open, and something left to give back. A button that
         * throws when pressed is worse than no button.
         */
        Boolean refundable = (p.Status__c == PAYMENT_CAPTURED || p.Status__c == PAYMENT_PARTIALLY_REFUNDED);
        Boolean settled = refund == null
            || (refund.Status__c != REFUND_SUBMITTED && refund.Status__c != REFUND_APPROVED);
        Decimal remaining = (p.Amount__c == null ? 0 : p.Amount__c)
            - (p.Total_Refunded__c == null ? 0 : p.Total_Refunded__c);
        row.canRequestRefund = refundable && settled && remaining > 0;
        return row;
    }

    // ------------------------------------------------------------------ writes

    /**
     * Raises a refund request against one of the caller's own payments.
     *
     * The whole amount, always: a payer asking for money back is asking for what they paid, and
     * offering them a box to type a partial figure into invites a dispute about arithmetic. The
     * merchant can approve less.
     *
     * @param paymentId  a payment belonging to the caller. Anything else is refused before a single
     *                   refund rule is consulted.
     * @param reasonCode the payer's reason; PayForceRefundController canonicalises it.
     */
    @AuraEnabled
    public static String requestRefund(Id paymentId, String reasonCode) {
        if (paymentId == null) {
            throw new AuraHandledException(NOT_YOURS_MESSAGE);
        }
        /*
         * The gate. Checked against the caller's own set rather than by re-reading the payment,
         * so an id the caller was never sent cannot get past this line however it was obtained.
         */
        if (!myPaymentIds().contains(paymentId)) {
            throw new AuraHandledException(NOT_YOURS_MESSAGE);
        }

        Payment__c payment = [
            SELECT Id, Amount__c, Total_Refunded__c
            FROM Payment__c
            WHERE Id = :paymentId
            LIMIT 1
        ];
        Decimal remaining = (payment.Amount__c == null ? 0 : payment.Amount__c)
            - (payment.Total_Refunded__c == null ? 0 : payment.Total_Refunded__c);

        // Past the gate, the merchant's own rules decide - amount, status, thresholds, audit.
        PayForceRefundController.RefundRow raised =
            PayForceRefundController.submitRefund(paymentId, remaining, reasonCode);
        return raised == null ? null : raised.name;
    }

    // ------------------------------------------------------------------ ownership

    /**
     * Every payment this caller was sent a link for.
     *
     * @return the ids, or empty when the caller has no email address on their user record
     */
    private static Set<Id> myPaymentIds() {
        String email = UserInfo.getUserEmail();
        if (String.isBlank(email)) {
            return new Set<Id>();
        }
        String needle = email.trim().toLowerCase();
        String pattern = '%' + needle + '%';

        Set<Id> ids = new Set<Id>();
        for (Payment_Request__c r : [
            SELECT Payment__c, Recipient_Email__c
            FROM Payment_Request__c
            WHERE Payment__c != NULL AND Recipient_Email__c LIKE :pattern
            LIMIT 500
        ]) {
            // LIKE found the address somewhere in the joined list; this proves it is one entry.
            for (String candidate : r.Recipient_Email__c.split(';')) {
                if (candidate.trim().toLowerCase() == needle) {
                    ids.add(r.Payment__c);
                    break;
                }
            }
        }
        return ids;
    }

    /** Surfaced so the page can say why the list is empty rather than showing a bare nothing. */
    @AuraEnabled(cacheable=true)
    public static String myEmail() {
        String email = UserInfo.getUserEmail();
        return String.isBlank(email) ? null : email;
    }
}