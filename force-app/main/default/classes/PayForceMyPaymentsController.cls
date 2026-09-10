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

    /**
     * One instalment plan the payer is on, with every instalment it was quoted as.
     *
     * The plan and its instalments travel together because neither is much use alone: an instalment
     * means nothing without the reference it belongs to, and a plan the payer cannot see the state
     * of is just a total they have already been told.
     */
    public class MyEmiPlanRow {
        @AuraEnabled public Id requestId;
        @AuraEnabled public String reference;
        @AuraEnabled public String merchantName;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public Integer months;
        @AuraEnabled public Decimal principal;
        @AuraEnabled public Decimal totalPayable;
        @AuraEnabled public Decimal amountDue;
        @AuraEnabled public Decimal interestRate;
        @AuraEnabled public Boolean noCost = false;
        /** Every instalment, in order, each carrying whether it is settled. */
        @AuraEnabled public List<PayForceEmiCalculator.Instalment> instalments =
            new List<PayForceEmiCalculator.Instalment>();

        /**
         * The link token the Pay button opens the checkout with, or null when there is nothing to
         * open - no link, or a link that is expired, voided or fully spent. The page shows the plan
         * either way: what is owed does not stop being owed because the link went stale, and a payer
         * looking at an instalment with no button needs to be able to say so to the merchant.
         */
        @AuraEnabled public String linkToken;
        @AuraEnabled public Boolean payable = false;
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

    /**
     * The instalment plans this payer was sent, newest first.
     *
     * Scoped exactly as getMyPayments is - the address on the request has to be one of the caller's
     * own - and then again by sharing, since this class is `with sharing` and the Customer Community
     * sharing set only reaches a Payment_Request__c whose Payer_Account__c is theirs. Two filters
     * for one question, deliberately: the email match is what this class has always meant by "mine",
     * and the sharing set is what makes it true rather than merely asserted.
     *
     * The instalments are rebuilt from the stored figures by PayForceEmiCalculator.schedule, the
     * same call the checkout makes, so this page and that one cannot disagree about what is owed.
     */
    @AuraEnabled(cacheable=true)
    public static List<MyEmiPlanRow> getMyEmiPlans() {
        String email = UserInfo.getUserEmail();
        if (String.isBlank(email)) {
            return new List<MyEmiPlanRow>();
        }
        String needle = email.trim().toLowerCase();

        List<Payment_Request__c> requests = [
            SELECT Id, Name, Amount__c, Recipient_Email__c, Merchant__r.Name,
                   Merchant__r.Default_Currency__c, EMI_Months__c, EMI_Interest_Rate__c,
                   EMI_Monthly_Amount__c, EMI_Total_Payable__c, EMI_No_Cost__c,
                   EMI_Principal_Amount__c, EMI_Instalments_Paid__c
            FROM Payment_Request__c
            WHERE EMI_Months__c != NULL AND Recipient_Email__c LIKE :('%' + needle + '%')
            ORDER BY CreatedDate DESC
            LIMIT 200
        ];

        Map<Id, Payment_Request__c> mine = new Map<Id, Payment_Request__c>();
        for (Payment_Request__c request : requests) {
            // LIKE found the address somewhere in the joined list; this proves it is one entry.
            for (String candidate : request.Recipient_Email__c.split(';')) {
                if (candidate.trim().toLowerCase() == needle) {
                    mine.put(request.Id, request);
                    break;
                }
            }
        }
        if (mine.isEmpty()) {
            return new List<MyEmiPlanRow>();
        }

        Map<Id, Payment_Link__c> linkByRequest = new Map<Id, Payment_Link__c>();
        for (Payment_Link__c link : [
            SELECT Payment_Request__c, Link_Token__c, Status__c, Expiry_Date__c,
                   Use_Count__c, Max_Allowed_Uses__c
            FROM Payment_Link__c
            WHERE Payment_Request__c IN :mine.keySet()
            ORDER BY CreatedDate ASC
        ]) {
            // Newest wins if a request somehow carries more than one: it is the live one.
            linkByRequest.put(link.Payment_Request__c, link);
        }

        List<MyEmiPlanRow> out = new List<MyEmiPlanRow>();
        for (Payment_Request__c request : requests) {
            if (!mine.containsKey(request.Id)) {
                continue;
            }
            out.add(planRowFor(request, linkByRequest.get(request.Id)));
        }
        return out;
    }

    private static MyEmiPlanRow planRowFor(Payment_Request__c request, Payment_Link__c link) {
        MyEmiPlanRow row = new MyEmiPlanRow();
        row.requestId = request.Id;
        row.reference = request.Name;
        row.merchantName = (request.Merchant__r == null) ? null : request.Merchant__r.Name;
        row.currencyCode = (request.Merchant__r == null) ? null : request.Merchant__r.Default_Currency__c;
        row.months = Integer.valueOf(request.EMI_Months__c);
        row.principal = (request.EMI_Principal_Amount__c != null)
            ? request.EMI_Principal_Amount__c
            : request.Amount__c;
        row.totalPayable = request.EMI_Total_Payable__c;
        row.interestRate = (request.EMI_Interest_Rate__c == null) ? 0 : request.EMI_Interest_Rate__c;
        row.noCost = (request.EMI_No_Cost__c == true);

        row.instalments = PayForceEmiCalculator.schedule(
            row.months,
            request.EMI_Monthly_Amount__c,
            request.EMI_Total_Payable__c,
            PayForceEmiCalculator.parsePaid(request.EMI_Instalments_Paid__c)
        );

        Decimal due = 0;
        for (PayForceEmiCalculator.Instalment instalment : row.instalments) {
            if (instalment.paid != true) {
                due += instalment.amount;
            }
        }
        row.amountDue = due.setScale(2, System.RoundingMode.HALF_UP);

        if (link != null && isOpen(link)) {
            row.linkToken = link.Link_Token__c;
            row.payable = (due > 0);
        }
        return row;
    }

    /**
     * Whether the link would still let the payer through.
     *
     * The same three rules PayForceCheckoutController.invalidReasonFor applies, asked here so the
     * button is absent rather than leading to a page that refuses. It is not a substitute for that
     * check - the checkout re-applies all of it - only a way of not offering what will be turned
     * down.
     */
    private static Boolean isOpen(Payment_Link__c link) {
        if (link.Status__c != 'Active') {
            return false;
        }
        if (link.Expiry_Date__c != null && link.Expiry_Date__c < System.now()) {
            return false;
        }
        if (link.Max_Allowed_Uses__c != null) {
            Decimal used = (link.Use_Count__c == null) ? 0 : link.Use_Count__c;
            return used < link.Max_Allowed_Uses__c;
        }
        return true;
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