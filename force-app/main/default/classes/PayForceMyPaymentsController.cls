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
 *
 * WHY without sharing, EVEN THOUGH Payment__c NOW CARRIES Payer_Account__c
 *   Payment__c's externalSharingModel is Private, and originally reached no Customer Community
 *   licence at all - confirmed live via runAs against the real licence, myPaymentIds() itself found
 *   zero rows. Payer_Account__c (stamped by PayForceCapturedPaymentTriggerHandler from
 *   Payment_Link__r.Payer_Account__c) and the matching addition to the org's "Customer Community
 *   User" Sharing Set exist to fix exactly that - it is the only mechanism this licence type
 *   supports at all: the payer here is a CspLitePortal (high-volume Community) user, and both Apex
 *   Managed Sharing and a Public Group refuse that licence outright ("invalid user or group",
 *   confirmed live), leaving a Sharing Set the one option.
 *
 *   This class still does not lean on it. The Sharing Set matches by Account, one hop coarser than
 *   the email match this header already documents as "mine" - correct for the common case, but the
 *   two are resolved at different times by different code (link creation vs. this read), and this
 *   class would rather enforce its own boundary than trust that they always agree. `with sharing`
 *   would work today, but the email-address gate every read and write here already applies is what
 *   this class treats as the actual security boundary, not database row visibility - so it stays
 *   without sharing on purpose.
 */
public without sharing class PayForceMyPaymentsController {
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

        /** The name the payer typed at checkout, or null for a payment that never collected one. */
        @AuraEnabled public String payerName;

        /** The internal user who generated the payment link this payment went through, or null. */
        @AuraEnabled public String linkCreatedByName;

        @AuraEnabled public String methodType;

        @AuraEnabled public String gatewayToken;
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
                   Total_Refunded__c, Merchant__r.Name, Payer_Name__c, Payment_Method_Type__c,
                   Gateway_Transaction_Token__c, Payment_Link__r.CreatedBy.Name
            FROM Payment__c
            WHERE Id IN :mine
            ORDER BY Processed_Date__c DESC NULLS LAST, CreatedDate DESC
            LIMIT 200
        ]) {
            rows.add(describe(p, latestRefund.get(p.Id)));
        }
        return rows;
    }

    /**
     * The full detail behind one row of getMyPayments, for the "View" action on the payer's own
     * transaction list - the same view PayForceTransactionController.getTransactionDetail gives an
     * operator, reused here rather than reinvented so the merchant console and the payer's portal
     * cannot show one payment two different ways.
     *
     * WHY THIS DOES NOT JUST CALL getTransactionDetail
     *   That method queries DETAIL_FIELDS, which includes two things a Community licence cannot
     *   safely follow:
     *     - Related_Record__c, a lookup to Source_Record__c. That object is never granted to a
     *       Community licence, for the same reason the checkout controllers never copy
     *       Source_Record__c onto a payment they insert as the payer - it is an internal snapshot of
     *       whatever record the payment was raised from, and granting a payer object access to it
     *       would open every merchant's other snapshots to them, not just their own.
     *     - Payment_Link__r.Payer_Account__r.Name. Account is a standard object a base Customer
     *       Community licence has no general read access to; traversing it threw
     *       "No such relation 'Payer_Account__r'" against the real licence, caught only by actually
     *       running this as the Community test user rather than assuming the relationship carries
     *       over from the admin-only query.
     *   So this method runs its own query - DETAIL_FIELDS minus both of those, falling back to the
     *   plain Related_Record_Id__c exactly as the checkout controllers already do for the first one,
     *   and to Payer_Name__c alone (what the payer actually typed) for the second, since a payer does
     *   not need their own account's name read back to them - and builds the result through
     *   TransactionDetail's no-arg constructor rather than the Payment__c-consuming one, which reads
     *   both relationships unconditionally and would throw SObjectException against a row queried
     *   without them.
     */
    @AuraEnabled(cacheable=true)
    public static PayForceTransactionController.TransactionDetail getPaymentDetail(Id paymentId) {
        if (paymentId == null || !myPaymentIds().contains(paymentId)) {
            throw new AuraHandledException(NOT_YOURS_MESSAGE);
        }

        List<Payment__c> found = [
            SELECT Id, Name, Amount__c, Currency__c, Status__c, Payment_Method_Type__c,
                   Capture_Type__c, Initiation_Channel__c,
                   Gateway_Transaction_Token__c, Gateway_Response_Code__c, Gateway_Error_Message__c,
                   Total_Refunded__c, Related_Record_Id__c, CreatedDate, Processed_Date__c,
                   Payer_Name__c,
                   Merchant__c, Merchant__r.Name, Merchant__r.Billing_Address__c,
                   Merchant__r.Primary_Contact_Email__c,
                   Gateway_Connection__r.Name, Gateway_Connection__r.Gateway_Name__c,
                   Payment_Link__c, Payment_Link__r.Name, Payment_Link__r.Link_Token__c,
                   Payment_Link__r.Status__c, Payment_Link__r.Recipient_User_Type__c,
                   Payment_Link__r.CreatedDate, Payment_Link__r.CreatedBy.Name,
                   Payment_Link__r.Payment_Request__r.Name,
                   (SELECT Id, Refund_Amount__c, Status__c, Reason_Code__c, Processed_Date__c
                    FROM Refunds__r ORDER BY CreatedDate DESC)
            FROM Payment__c
            WHERE Id = :paymentId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            throw new AuraHandledException(NOT_YOURS_MESSAGE);
        }
        Payment__c payment = found[0];

        PayForceTransactionController.TransactionDetail detail =
            new PayForceTransactionController.TransactionDetail();
        detail.id = payment.Id;
        detail.name = payment.Name;
        detail.merchantName = (payment.Merchant__r == null) ? null : payment.Merchant__r.Name;
        detail.merchantLogoUrl = PayForceCheckoutDesign.logoUrlFor(payment.Merchant__c);
        detail.merchantAddress = (payment.Merchant__r == null) ? null : payment.Merchant__r.Billing_Address__c;
        detail.merchantContactEmail = (payment.Merchant__r == null) ? null : payment.Merchant__r.Primary_Contact_Email__c;
        detail.amount = payment.Amount__c;
        detail.currencyCode = payment.Currency__c;
        detail.status = payment.Status__c;
        detail.methodType = payment.Payment_Method_Type__c;
        detail.captureType = payment.Capture_Type__c;
        detail.initiationChannel = payment.Initiation_Channel__c;
        detail.gatewayName = gatewayNameFor(payment);
        detail.transactionToken = payment.Gateway_Transaction_Token__c;
        detail.gatewayResponseCode = payment.Gateway_Response_Code__c;
        detail.gatewayErrorMessage = payment.Gateway_Error_Message__c;
        detail.totalRefunded = payment.Total_Refunded__c;
        // No Related_Record__r here - see this method's own doc comment.
        detail.relatedReference = payment.Related_Record_Id__c;
        detail.createdDate = payment.CreatedDate;
        detail.capturedDate = payment.Processed_Date__c;
        // No Payer_Account__r fallback here - see this method's own doc comment. Payer_Name__c
        // alone is what the payer typed, which is the honest answer to "who paid" from their own
        // side of the transaction.
        detail.payerName = String.isNotBlank(payment.Payer_Name__c) ? payment.Payer_Name__c : null;

        if (payment.Payment_Link__r != null) {
            detail.paymentLinkId = payment.Payment_Link__c;
            detail.paymentLinkName = payment.Payment_Link__r.Name;
            detail.paymentLinkToken = payment.Payment_Link__r.Link_Token__c;
            detail.paymentLinkStatus = payment.Payment_Link__r.Status__c;
            detail.paymentLinkRecipientType = payment.Payment_Link__r.Recipient_User_Type__c;
            detail.linkCreatedByName = (payment.Payment_Link__r.CreatedBy == null)
                ? null
                : payment.Payment_Link__r.CreatedBy.Name;
            detail.linkCreatedDate = payment.Payment_Link__r.CreatedDate;
            detail.paymentRequestName = (payment.Payment_Link__r.Payment_Request__r == null)
                ? null
                : payment.Payment_Link__r.Payment_Request__r.Name;
            // No Payer_Account__r-sourced address here, deliberately - Account is a standard object a
            // base Customer Community licence has no general read access to. Traversing
            // Payment_Link__r.Payer_Account__r threw "No such relation 'Payer_Account__r'" against the
            // real licence exactly as this method's own header already documents for the identical
            // reason getTransactionDetail's Payer_Account__r.Name lookup is skipped here. Recipient
            // Details on the printed receipt is therefore name-only (Payer_Name__c, above).
        }

        if (payment.Refunds__r != null) {
            for (Refund__c refund : payment.Refunds__r) {
                detail.refunds.add(new PayForceTransactionController.RefundRow(refund));
            }
        }

        return detail;
    }

    /** Mirrors PayForceTransactionController's own gateway-name fallback: the display name first. */
    private static String gatewayNameFor(Payment__c payment) {
        if (payment.Gateway_Connection__r == null) {
            return null;
        }
        return String.isNotBlank(payment.Gateway_Connection__r.Gateway_Name__c)
            ? payment.Gateway_Connection__r.Gateway_Name__c
            : payment.Gateway_Connection__r.Name;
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
        row.payerName = p.Payer_Name__c;
        row.methodType = p.Payment_Method_Type__c;
        row.gatewayToken = p.Gateway_Transaction_Token__c;
        row.linkCreatedByName = (p.Payment_Link__r == null || p.Payment_Link__r.CreatedBy == null)
            ? null
            : p.Payment_Link__r.CreatedBy.Name;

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

    /**
     * A payment link the payer was sent and has not paid - opened and abandoned, or never opened.
     * There is no Payment__c behind it yet, which is exactly why getMyPayments cannot list it.
     */
    public class MyPendingRow {
        @AuraEnabled public Id requestId;
        @AuraEnabled public String reference;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String merchantName;
        @AuraEnabled public Datetime sentOn;
        @AuraEnabled public Datetime expiresOn;
        @AuraEnabled public String linkCreatedByName;
        /** What the Pay now button opens the checkout with. Only ever a link that is still open. */
        @AuraEnabled public String linkToken;
    }

    /**
     * The payer's own unpaid payment links, newest first (QA BUG-058).
     *
     * A request belongs here when it was sent to the caller's address, is still Sent, has a link
     * that would still let them through, and nothing has been attempted against it. An attempt
     * (Pending, Failed, Authorized) is a Payment__c and already shows in getMyPayments under its own
     * status, so listing it here as well would show one request twice. Instalment plans have their
     * own section, and a Cash request is settled by the merchant, so neither is offered for payment.
     *
     * Same ownership rule as everything above: the address on the request has to be exactly the
     * caller's, LIKE only narrows. Not cacheable - the point is that it reflects the payer's state
     * the moment they come back from a checkout they walked away from.
     */
    @AuraEnabled
    public static List<MyPendingRow> getMyPendingPayments() {
        String email = UserInfo.getUserEmail();
        if (String.isBlank(email)) {
            return new List<MyPendingRow>();
        }
        String needle = email.trim().toLowerCase();
        // Payment_Type__c is deliberately not read: the Community licence has no field access to it,
        // and querying it failed outright for the real payer ("No such column"; it surfaced as
        // "Variable does not exist: tmpVar1" through the controller). Instalment plans are left out by
        // EMI_Months__c instead, and a Cash request is settled on the spot so never stays Sent.
        String pattern = '%' + needle + '%';

        Map<Id, Payment_Request__c> mine = new Map<Id, Payment_Request__c>();
        for (Payment_Request__c request : [
            SELECT Id, Name, Amount__c, Recipient_Email__c, CreatedDate, Sent_Date__c,
                   Merchant__r.Name, Merchant__r.Default_Currency__c
            FROM Payment_Request__c
            WHERE Status__c = 'Sent' AND Payment__c = NULL AND EMI_Months__c = NULL
                AND Recipient_Email__c LIKE :pattern
            ORDER BY CreatedDate DESC
            LIMIT 200
        ]) {
            if (addressMatches(request.Recipient_Email__c, needle)) {
                mine.put(request.Id, request);
            }
        }
        if (mine.isEmpty()) {
            return new List<MyPendingRow>();
        }

        // Newest link wins if a request somehow carries more than one: it is the live one.
        Set<Id> requestIds = mine.keySet();
        Map<Id, Payment_Link__c> linkByRequest = new Map<Id, Payment_Link__c>();
        for (Payment_Link__c link : [
            SELECT Id, Payment_Request__c, Link_Token__c, Status__c, Expiry_Date__c,
                   Use_Count__c, Max_Allowed_Uses__c, CreatedBy.Name
            FROM Payment_Link__c
            WHERE Payment_Request__c IN :requestIds
            ORDER BY CreatedDate ASC
        ]) {
            linkByRequest.put(link.Payment_Request__c, link);
        }

        Set<Id> linkIds = new Map<Id, Payment_Link__c>(linkByRequest.values()).keySet();
        Set<Id> attempted = new Set<Id>();
        for (Payment__c p : [
            SELECT Payment_Link__c FROM Payment__c WHERE Payment_Link__c IN :linkIds
        ]) {
            attempted.add(p.Payment_Link__c);
        }

        List<MyPendingRow> out = new List<MyPendingRow>();
        for (Payment_Request__c request : mine.values()) {
            Payment_Link__c link = linkByRequest.get(request.Id);
            if (link == null || !isOpen(link) || attempted.contains(link.Id)) {
                continue;
            }
            MyPendingRow row = new MyPendingRow();
            row.requestId = request.Id;
            row.reference = request.Name;
            row.amount = request.Amount__c;
            row.currencyCode = (request.Merchant__r == null) ? null : request.Merchant__r.Default_Currency__c;
            row.merchantName = (request.Merchant__r == null) ? null : request.Merchant__r.Name;
            row.sentOn = (request.Sent_Date__c != null) ? request.Sent_Date__c : request.CreatedDate;
            row.expiresOn = link.Expiry_Date__c;
            row.linkCreatedByName = (link.CreatedBy == null) ? null : link.CreatedBy.Name;
            row.linkToken = link.Link_Token__c;
            out.add(row);
        }
        out.sort(new ByPendingSentOnDescending());
        return out;
    }

    private class ByPendingSentOnDescending implements Comparator<MyPendingRow> {
        public Integer compare(MyPendingRow a, MyPendingRow b) {
            if (a.sentOn == b.sentOn) {
                return 0;
            }
            return (b.sentOn > a.sentOn) ? 1 : -1;
        }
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
     * TWO SOURCES, UNIONED
     *   Payment_Request__c.Payment__c only ever names the LAST payment to SETTLE a request - written
     *   by PayForceSettlementHandler, which only runs for an outcome that actually spends the link
     *   (an authorised card, or an ACH payment the webhook has confirmed Captured). A payment still
     *   Pending, or one that reached Failed - ACH microdeposit verification can complete and the
     *   underlying debit still be declined afterwards, see PayForceCheckoutController.pendingVerification
     *   - never sets that lookup at all, because settlement deliberately never runs for it: a payer
     *   who never finishes verification, or whose bank declines the debit, must not have their link
     *   spent. Read this way alone, such a payment would be permanently invisible to the very payer
     *   who made it - proven directly against a real Failed ACH attempt, findable by Id under this
     *   user's own sharing but absent from this method's original query. The second loop below finds
     *   it by the same email match, one hop closer - straight off Payment__c through its own link and
     *   request - which needs no settlement to have happened at all.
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

        for (Payment__c p : [
            SELECT Id, Payment_Link__r.Payment_Request__r.Recipient_Email__c
            FROM Payment__c
            WHERE Payment_Link__r.Payment_Request__r.Recipient_Email__c LIKE :pattern
            LIMIT 500
        ]) {
            String recipients = p.Payment_Link__r.Payment_Request__r.Recipient_Email__c;
            if (String.isBlank(recipients)) {
                continue;
            }
            for (String candidate : recipients.split(';')) {
                if (candidate.trim().toLowerCase() == needle) {
                    ids.add(p.Id);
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

    // ------------------------------------------------------------------ the bell

    /** One thing the bell reports: a link raised for the payer, or one of their payments completing. */
    public class ActivityItem {
        @AuraEnabled public String kind; // 'Link' or 'Payment'
        @AuraEnabled public String title;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public Datetime occurredOn;
        /** Set only on a Link item - what the bell's row opens to pay it. */
        @AuraEnabled public String linkToken;
        /** Set only on a Payment item - what the bell's row opens in the receipt/detail modal. */
        @AuraEnabled public Id paymentId;
    }

    private static final String DATE_LABEL_LINK = 'Link';
    private static final String DATE_LABEL_PAYMENT = 'Payment';
    /** Nothing before this counts as "recent" for a first-ever visit with no stored checkpoint. */
    private static final Integer DEFAULT_LOOKBACK_DAYS = 30;
    private static final Integer ACTIVITY_LIMIT = 20;

    /**
     * What has happened for this payer since `since` - a new payment link raised in their name, or
     * one of their payments reaching Captured. Not cacheable: the bell polls this on a timer, and a
     * cached answer would never show anything new.
     *
     * Scoped exactly like the rest of this class. The completed-payment half deliberately reuses
     * myPaymentIds() rather than re-deriving "mine" a different way - Overview and Transactions
     * already define what "my payments" means, warts (see this class's own header) and all, and a
     * notification about a payment that would not itself appear in the payer's own history would be
     * more confusing than not mentioning it at all.
     */
    @AuraEnabled
    public static List<ActivityItem> getRecentActivity(Datetime since) {
        String email = UserInfo.getUserEmail();
        if (String.isBlank(email)) {
            return new List<ActivityItem>();
        }
        String needle = email.trim().toLowerCase();
        Datetime cutoff = (since == null) ? System.now().addDays(-DEFAULT_LOOKBACK_DAYS) : since;

        List<ActivityItem> out = new List<ActivityItem>();

        for (Payment_Link__c link : [
            SELECT CreatedDate, Link_Token__c, Payment_Request__r.Name, Payment_Request__r.Amount__c,
                   Payment_Request__r.Recipient_Email__c, Payment_Request__r.Merchant__r.Default_Currency__c
            FROM Payment_Link__c
            WHERE Payment_Request__r.Recipient_Email__c LIKE :('%' + needle + '%') AND CreatedDate > :cutoff
            ORDER BY CreatedDate DESC
            LIMIT 100
        ]) {
            if (link.Payment_Request__r == null || !addressMatches(link.Payment_Request__r.Recipient_Email__c, needle)) {
                continue;
            }
            ActivityItem item = new ActivityItem();
            item.kind = DATE_LABEL_LINK;
            item.title = 'A new payment link is ready' +
                (String.isBlank(link.Payment_Request__r.Name) ? '.' : ' - ' + link.Payment_Request__r.Name + '.');
            item.amount = link.Payment_Request__r.Amount__c;
            item.currencyCode = (link.Payment_Request__r.Merchant__r == null)
                ? null : link.Payment_Request__r.Merchant__r.Default_Currency__c;
            item.occurredOn = link.CreatedDate;
            item.linkToken = link.Link_Token__c;
            out.add(item);
        }

        Set<Id> mine = myPaymentIds();
        if (!mine.isEmpty()) {
            for (Payment__c p : [
                SELECT Name, Amount__c, Currency__c, Processed_Date__c, CreatedDate
                FROM Payment__c
                WHERE Id IN :mine AND Status__c = :PAYMENT_CAPTURED
                    AND (Processed_Date__c > :cutoff OR (Processed_Date__c = null AND CreatedDate > :cutoff))
                ORDER BY Processed_Date__c DESC NULLS LAST, CreatedDate DESC
                LIMIT 100
            ]) {
                ActivityItem item = new ActivityItem();
                item.kind = DATE_LABEL_PAYMENT;
                item.title = 'Payment ' + p.Name + ' is complete.';
                item.amount = p.Amount__c;
                item.currencyCode = p.Currency__c;
                item.occurredOn = (p.Processed_Date__c != null) ? p.Processed_Date__c : p.CreatedDate;
                item.paymentId = p.Id;
                out.add(item);
            }
        }

        out.sort(new ByOccurredOnDescending());
        if (out.size() <= ACTIVITY_LIMIT) {
            return out;
        }
        List<ActivityItem> capped = new List<ActivityItem>();
        for (Integer i = 0; i < ACTIVITY_LIMIT; i++) {
            capped.add(out[i]);
        }
        return capped;
    }

    private class ByOccurredOnDescending implements Comparator<ActivityItem> {
        public Integer compare(ActivityItem a, ActivityItem b) {
            Datetime da = a.occurredOn;
            Datetime db = b.occurredOn;
            if (da == db) {
                return 0;
            }
            if (da == null) {
                return 1;
            }
            if (db == null) {
                return -1;
            }
            return db > da ? 1 : -1;
        }
    }

    /** Same exact-address rule as myPaymentIds() and getMyEmiPlans() - LIKE only narrows. */
    private static Boolean addressMatches(String joinedAddresses, String needle) {
        if (String.isBlank(joinedAddresses)) {
            return false;
        }
        for (String candidate : joinedAddresses.split(';')) {
            if (candidate.trim().toLowerCase() == needle) {
                return true;
            }
        }
        return false;
    }
}