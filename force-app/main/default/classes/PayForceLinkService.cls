/**
 * Turns a Salesforce record into a payment link, and sends it to whoever has to pay.
 *
 * THE TOKEN IS THE WHOLE CREDENTIAL
 *   A payer never signs in. The only thing standing between the open internet and somebody else's
 *   checkout is the token in the URL, so it is 256 bits of platform randomness rather than
 *   anything derived from the record, the amount or the time. Guessing one is not a realistic
 *   attack; enumerating record ids would have been.
 *
 * WHY THE REQUEST AND THE LINK ARE TWO RECORDS
 *   Payment_Request__c is what is owed, Payment_Link__c is one way of asking for it. Keeping them
 *   apart means the same request can be re-sent with a fresh link after the first expires, without
 *   losing the history of what was asked for or how many times.
 *
 * ORDER OF OPERATIONS
 *   Email is sent after the records commit, never before. A link that was emailed but not saved is
 *   a link that resolves to nothing, which is worse than one that was saved but not emailed.
 */
public with sharing class PayForceLinkService {

    /** Hex from a 256-bit platform key: unguessable, URL-safe, fixed length. */
    private static final Integer TOKEN_BYTES = 32;
    /** What a link gets when its object has no mapping, or the mapping has no window of its own. */
    private static final Integer DEFAULT_VALID_DAYS = PayForceObjectMappingService.DEFAULT_LINK_VALIDITY_DAYS;
    private static final Integer DEFAULT_MAX_USES = 1;
    private static final String DEFAULT_CURRENCY = 'USD';

    /** The Recent Transactions tab is a summary, not the Transactions list view. 50 rows is plenty. */
    private static final Integer MAX_RELATED_REQUESTS = 50;

    /**
     * The public, data-free page every payment link routes through - see payforceLinkLanding. Must
     * match the URL of the Experience Builder page carrying that component exactly, including the
     * leading slash.
     *
     * Both audiences are addressed relative to the site root, so Site_URL__c means one thing only -
     * the root of the Experience site - rather than meaning the root for one audience and a page
     * for the other. Those two readings cannot both hold at once, and while they did, one audience
     * was always pointed at the wrong page.
     */
    private static final String LANDING_PATH = '/link';

    /** Payment_Request__c.Payment_Type__c - added for the Recurring Payment feature. */
    private static final String PAYMENT_TYPE_GENERATE_LINK = 'Generate Link';
    private static final String PAYMENT_TYPE_EMI = 'EMI';

    public class LinkException extends Exception {}

    // ------------------------------------------------------------------ wrapper

    public class GeneratedLink {
        @AuraEnabled public Id paymentLinkId;
        @AuraEnabled public Id paymentRequestId;
        @AuraEnabled public String token;
        @AuraEnabled public String url;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public Datetime expiresOn;
        /** Addresses the link actually reached, so the UI reports what happened rather than what was asked. */
        @AuraEnabled public List<String> sentTo = new List<String>();
        @AuraEnabled public String deliveryNote;
    }

    /** One Community/Experience Cloud user the "Send To" dropdown can offer. */
    public class CommunityUserRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String email;
    }

    /** What the record page needs before it can offer to raise a link. */
    public class LinkContext {
        @AuraEnabled public Id merchantId;
        @AuraEnabled public String merchantName;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String recordName;
        @AuraEnabled public Decimal suggestedAmount;
        @AuraEnabled public String suggestedAmountSource;
        @AuraEnabled public Boolean gatewayReady = false;
        /** False when the merchant has no active Site_Configuration__c - see checkoutUrl's own fallback. */
        @AuraEnabled public Boolean siteReady = false;
        /**
         * True until proven otherwise by a real record: with no recordId (an App Page with nothing
         * to check) there is nothing to block on, so this starts true rather than guessing at a
         * record this call was never given.
         */
        @AuraEnabled public Boolean mappingReady = true;
        @AuraEnabled public String blocker;
        @AuraEnabled public List<String> defaultRecipients = new List<String>();
        /** The mapping's link window for this record's object, or the default when it has none. */
        @AuraEnabled public Integer defaultValidDays = DEFAULT_VALID_DAYS;
    }

    /**
     * One row of the Recent Transactions tab: a payment request raised against this record, and
     * whatever became of it.
     *
     * TWO STATUSES, ON PURPOSE
     *   requestStatus is where the ask stands - Draft, Sent, Expired, Paid, Cancelled.
     *   paymentStatus is what the money did - Captured, Authorized, Failed, and so on - and is
     *   null until somebody actually pays, because Payment_Request__c.Payment__c is only filled in
     *   when a checkout settles it. The tab shows the payment status and falls back to the request
     *   status, so a row is never blank and never claims a payment that does not exist.
     *
     * `currencyCode` rather than `currency` because `currency` is a reserved word in Apex, matching
     * PayForceTransactionController.TransactionRow. Payment_Request__c carries no currency field of
     * its own, so it is read off the payment and falls back to the merchant default.
     */
    public class RelatedRequest {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String requestStatus;
        @AuraEnabled public String paymentStatus;
        @AuraEnabled public Id paymentId;
        @AuraEnabled public String methodType;
        @AuraEnabled public String paymentType;
        @AuraEnabled public String recipientEmail;
        @AuraEnabled public Decimal refundedAmount;
        /** The gateway that took the payment; the refund form needs it to know whether a partial refund is allowed. */
        @AuraEnabled public String gatewayName;
        @AuraEnabled public String failureReason;
        @AuraEnabled public String deliveryChannel;
        @AuraEnabled public Date dueDate;
        /** When a Scheduled request will actually fire - a real moment, not just the day dueDate carries. */
        @AuraEnabled public Datetime scheduledDateTime;
        @AuraEnabled public Datetime sentDate;
        @AuraEnabled public Datetime createdDate;
        @AuraEnabled public Datetime processedDate;
    }

    // ------------------------------------------------------------------ context

    /**
     * Reads what can be known about a record before anyone types anything: which merchant it
     * belongs to, whether a gateway is live, and what the amount probably is.
     */
    @AuraEnabled(cacheable=true)
    public static LinkContext getLinkContext(Id recordId) {
        LinkContext ctx = new LinkContext();

        Merchant__c merchant = defaultMerchant();
        if (merchant == null) {
            ctx.blocker = 'No merchant is set up yet. Finish the Configuration Hub first.';
            return ctx;
        }
        ctx.merchantId = merchant.Id;
        ctx.merchantName = merchant.Name;
        ctx.currencyCode = String.isNotBlank(merchant.Default_Currency__c)
            ? merchant.Default_Currency__c.trim().toUpperCase()
            : DEFAULT_CURRENCY;

        ctx.gatewayReady = [
            SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :merchant.Id AND Is_Active__c = TRUE
        ] > 0;
        if (!ctx.gatewayReady) {
            ctx.blocker = 'This merchant has no active gateway connection, so a link would have nowhere to send the payment.';
        }

        ctx.siteReady = [
            SELECT COUNT() FROM Site_Configuration__c WHERE Merchant__c = :merchant.Id AND Is_Active__c = TRUE
        ] > 0;
        if (ctx.gatewayReady && !ctx.siteReady) {
            ctx.blocker = 'Payments are currently paused for this site. Please ask your administrator to ' +
                'activate the site before generating payment links.';
        }

        if (recordId != null) {
            readSourceRecord(recordId, ctx);
        }
        return ctx;
    }

    /**
     * Pulls the name, a likely amount, and a default recipient off the record the link is being
     * raised from.
     *
     * The amount field is whatever Payment_Object_Mapping__c says it is for that object. When no
     * mapping exists the amount is simply left blank for the user to type, because guessing at a
     * currency field by name is how a link ends up asking for the wrong number. The recipient
     * works the same way off Reference_Field_API_Name__c, which the Config Hub now offers only
     * as an Email-mapping choice - the instanceof check below is what stops an object mapped
     * before that change, still pointing at some other field type, from feeding a non-address
     * into Send To.
     */
    private static void readSourceRecord(Id recordId, LinkContext ctx) {
        String objectApiName = recordId.getSObjectType().getDescribe().getName();

        List<Payment_Object_Mapping__c> mappings = [
            SELECT Amount_Field_API_Name__c, Reference_Field_API_Name__c, Link_Validity_Days__c
            FROM Payment_Object_Mapping__c
            WHERE Object_API_Name__c = :objectApiName AND Is_Enabled__c = TRUE
            LIMIT 1
        ];
        if (!mappings.isEmpty()) {
            ctx.defaultValidDays = PayForceObjectMappingService.effectiveLinkValidityDays(mappings[0].Link_Validity_Days__c);
        }

        // Same priority order as gatewayReady/siteReady above - whichever is wrong first is the
        // one message on screen, not the last blocker to run overwriting an earlier, truer one.
        ctx.mappingReady = !mappings.isEmpty();
        if (ctx.gatewayReady && ctx.siteReady && !ctx.mappingReady) {
            ctx.blocker = 'This kind of record (' + recordId.getSObjectType().getDescribe().getLabel() +
                ') is not set up to raise payments right now. Please ask your administrator to enable it ' +
                'in the Configuration Hub.';
        }

        Set<String> fields = new Set<String>{ 'Id' };
        Map<String, Schema.SObjectField> describe = recordId.getSObjectType().getDescribe().fields.getMap();
        if (describe.containsKey('Name')) {
            fields.add('Name');
        }
        String amountField = mappings.isEmpty() ? null : mappings[0].Amount_Field_API_Name__c;
        if (String.isNotBlank(amountField) && describe.containsKey(amountField.toLowerCase())) {
            fields.add(amountField);
        } else {
            amountField = null;
        }
        String emailField = mappings.isEmpty() ? null : mappings[0].Reference_Field_API_Name__c;
        if (String.isNotBlank(emailField) && describe.containsKey(emailField.toLowerCase())) {
            fields.add(emailField);
        } else {
            emailField = null;
        }

        String soql = 'SELECT ' + String.join(new List<String>(fields), ', ') +
            ' FROM ' + String.escapeSingleQuotes(objectApiName) + ' WHERE Id = :recordId LIMIT 1';
        List<SObject> rows = Database.query(soql);
        if (rows.isEmpty()) {
            return;
        }

        SObject row = rows[0];
        ctx.recordName = fields.contains('Name') ? String.valueOf(row.get('Name')) : String.valueOf(recordId);
        if (amountField != null) {
            Object value = row.get(amountField);
            if (value instanceof Decimal) {
                ctx.suggestedAmount = (Decimal) value;
                ctx.suggestedAmountSource = objectApiName + '.' + amountField;
            }
        }
        if (emailField != null) {
            Object value = row.get(emailField);
            if (value instanceof String && String.isNotBlank((String) value) && ((String) value).contains('@')) {
                ctx.defaultRecipients = new List<String>{ (String) value };
            }
        }
    }

    /**
     * How many days a link raised from this record should stay valid: the window on the enabled
     * mapping for the record's object, or the default when there is no record, no mapping, or the
     * mapping has no window. Read fresh at the moment a link is raised, never taken from a value the
     * page cached earlier, so an admin's change applies to the very next link.
     */
    private static Integer mappedValidDays(Id recordId) {
        if (recordId == null) {
            return DEFAULT_VALID_DAYS;
        }
        String objectApiName = recordId.getSObjectType().getDescribe().getName();
        List<Payment_Object_Mapping__c> mappings = [
            SELECT Link_Validity_Days__c
            FROM Payment_Object_Mapping__c
            WHERE Object_API_Name__c = :objectApiName AND Is_Enabled__c = TRUE
            LIMIT 1
        ];
        return mappings.isEmpty()
            ? DEFAULT_VALID_DAYS
            : PayForceObjectMappingService.effectiveLinkValidityDays(mappings[0].Link_Validity_Days__c);
    }

    /**
     * The mapped amount field's current value on this record - null when there is no enabled
     * mapping for its object type, no amount field configured on it, or the field does not
     * describe as numeric.
     *
     * The one place raiseLink checks a link is never raised for more than a source record still
     * shows as owed. Deliberately re-reads the record rather than trusting getLinkContext's own
     * suggestedAmount: that value is read once, to pre-fill a form, and the same record can change
     * - or another link can already be in flight - between then and the moment this link is
     * actually raised.
     */
    public static Decimal currentMappedAmount(Id recordId) {
        String objectApiName = recordId.getSObjectType().getDescribe().getName();

        List<Payment_Object_Mapping__c> mappings = [
            SELECT Amount_Field_API_Name__c
            FROM Payment_Object_Mapping__c
            WHERE Object_API_Name__c = :objectApiName AND Is_Enabled__c = TRUE
            LIMIT 1
        ];
        if (mappings.isEmpty() || String.isBlank(mappings[0].Amount_Field_API_Name__c)) {
            return null;
        }
        String amountField = mappings[0].Amount_Field_API_Name__c;

        Map<String, Schema.SObjectField> describe = recordId.getSObjectType().getDescribe().fields.getMap();
        if (!describe.containsKey(amountField.toLowerCase())) {
            return null;
        }

        String soql = 'SELECT ' + String.escapeSingleQuotes(amountField) +
            ' FROM ' + String.escapeSingleQuotes(objectApiName) + ' WHERE Id = :recordId LIMIT 1';
        List<SObject> rows = Database.query(soql);
        if (rows.isEmpty()) {
            return null;
        }
        Object value = rows[0].get(amountField);
        return (value instanceof Decimal) ? (Decimal) value : null;
    }

    // ------------------------------------------------------------------ community users

    /**
     * Community/Experience Cloud users the "Send To" dropdown can offer, when Community User is
     * chosen as the recipient type.
     *
     * Membership mirrors the same check PayForceConfigController.getSetupState uses to decide
     * permissionsConfigured: any Permission Set named PayForce* that is not profile-owned. That
     * is the Permission Set "configured in the Configuration Hub" - the Hub does not store a
     * separate name for it, it just confirms one of these is assigned to somebody.
     *
     * Filtered to User.ContactId != null so this offers portal/Experience Cloud users only, not
     * internal staff who happen to hold the same Permission Set.
     */
    @AuraEnabled(cacheable=true)
    public static List<CommunityUserRow> getCommunityUsers() {
        Map<Id, CommunityUserRow> byId = new Map<Id, CommunityUserRow>();
        for (PermissionSetAssignment psa : [
            SELECT Assignee.Id, Assignee.Name, Assignee.Email
            FROM PermissionSetAssignment
            WHERE PermissionSet.Name LIKE 'PayForce%'
              AND PermissionSet.IsOwnedByProfile = FALSE
              AND Assignee.IsActive = TRUE
              AND Assignee.ContactId != NULL
            ORDER BY Assignee.Name
            LIMIT 500
        ]) {
            if (!byId.containsKey(psa.Assignee.Id) && String.isNotBlank(psa.Assignee.Email)) {
                CommunityUserRow row = new CommunityUserRow();
                row.id = psa.Assignee.Id;
                row.name = psa.Assignee.Name;
                row.email = psa.Assignee.Email;
                byId.put(row.id, row);
            }
        }
        return byId.values();
    }

    // ------------------------------------------------------------------ related requests

    /**
     * Every payment request raised against this record, newest first, carrying the status of the
     * payment that settled it.
     *
     * WHY THE REQUEST AND NOT THE PAYMENT
     *   A request exists the moment somebody asks for money; a payment exists only once somebody
     *   pays. Listing requests therefore shows the whole story - what was asked for and never paid
     *   included - where listing payments silently drops every unpaid ask. Payment_Request__c is
     *   also the record generateLink has always stamped with Related_Record_Id__c, so the history
     *   already on the org appears here without a backfill.
     *
     * Related_Record_Id__c is text rather than a lookup, because a request can be raised from any
     * object and a polymorphic lookup does not exist. That means the filter binds an id as a
     * string, and it binds both the 18- and the 15-character form: a value that arrived from a URL
     * or a data load may be the short one. A tab that silently shows nothing is indistinguishable
     * from a record nobody ever asked to pay, which is the one failure worth an extra bind.
     *
     * Read in user mode, so field-level security decides what a record-page user sees here - the
     * same rule the Transactions list view applies. The gateway token is not selected at all: it is
     * of no use on a record page and not worth widening the read for.
     */
    @AuraEnabled(cacheable=true)
    public static List<RelatedRequest> getRelatedRequests(Id recordId) {
        List<RelatedRequest> rows = new List<RelatedRequest>();
        if (recordId == null) {
            return rows;
        }

        String id18 = String.valueOf(recordId);
        Set<String> keys = new Set<String>{ id18, id18.left(15) };
        Integer rowLimit = MAX_RELATED_REQUESTS;
        String queryString = 
        'SELECT Id, Name, Amount__c, Status__c, Due_Date__c, Scheduled_Date_Time__c, Sent_Date__c, ' +
        '       Delivery_Channel__c, CreatedDate, ' +
        '       Merchant__r.Default_Currency__c, ' +
        '       Payment__c, Payment__r.Status__c, Payment__r.Currency__c, ' +
        '       Payment__r.Payment_Method_Type__c, Payment__r.Total_Refunded__c, ' +
        '       Payment__r.Processed_Date__c, Payment__r.Gateway_Error_Message__c ' +
        'FROM Payment_Request__c ' +
        'WHERE Related_Record_Id__c IN :keys ' +
        'WITH USER_MODE ' +
        'ORDER BY CreatedDate DESC, Name DESC ' +
        'LIMIT :rowLimit';

        // Print the query to the Salesforce debug logs
        System.debug('Executing SOQL Query: ' + queryString);
        for (Payment_Request__c request : [
            SELECT Id, Name, Amount__c, Status__c, Due_Date__c, Scheduled_Date_Time__c, Sent_Date__c,
                   Delivery_Channel__c, Payment_Type__c, Recipient_Email__c, CreatedDate,
                   Merchant__r.Default_Currency__c,
                   Payment__c, Payment__r.Status__c, Payment__r.Currency__c,
                   Payment__r.Payment_Method_Type__c, Payment__r.Total_Refunded__c,
                   Payment__r.Processed_Date__c, Payment__r.Gateway_Error_Message__c,
                   Payment__r.Gateway_Connection__r.Gateway_Name__c
            FROM Payment_Request__c
            WHERE Related_Record_Id__c IN :keys
            WITH USER_MODE
            ORDER BY CreatedDate DESC, Name DESC
            LIMIT :rowLimit
        ]) {
            RelatedRequest row = new RelatedRequest();
            row.id = request.Id;
            row.name = request.Name;
            row.amount = request.Amount__c;
            row.currencyCode = currencyOf(request);
            row.requestStatus = request.Status__c;
            row.scheduledDateTime = request.Scheduled_Date_Time__c;
            row.deliveryChannel = request.Delivery_Channel__c;
            row.paymentType = request.Payment_Type__c;
            row.recipientEmail = request.Recipient_Email__c;
            row.dueDate = request.Due_Date__c;
            row.sentDate = request.Sent_Date__c;
            row.createdDate = request.CreatedDate;
            row.paymentId = request.Payment__c;

            // Everything below this line is null until a checkout actually settles the request.
            if (request.Payment__r != null) {
                row.paymentStatus = request.Payment__r.Status__c;
                row.methodType = request.Payment__r.Payment_Method_Type__c;
                row.refundedAmount = request.Payment__r.Total_Refunded__c;
                if (request.Payment__r.Gateway_Connection__r != null) {
                    row.gatewayName = request.Payment__r.Gateway_Connection__r.Gateway_Name__c;
                }
                row.failureReason = request.Payment__r.Gateway_Error_Message__c;
                row.processedDate = request.Payment__r.Processed_Date__c;
            }
            rows.add(row);
        }
        return rows;
    }

    /**
     * What currency to show a request in.
     *
     * Payment_Request__c has no currency field, so the figure is only ever as good as what settled
     * it. The payment is the fact; the merchant default is the best guess before one exists; USD is
     * the same fallback generateLink uses, so an unpaid request and the link it produced agree.
     */
    private static String currencyOf(Payment_Request__c request) {
        if (request.Payment__r != null && String.isNotBlank(request.Payment__r.Currency__c)) {
            return request.Payment__r.Currency__c;
        }
        if (request.Merchant__r != null && String.isNotBlank(request.Merchant__r.Default_Currency__c)) {
            return request.Merchant__r.Default_Currency__c;
        }
        return DEFAULT_CURRENCY;
    }

    // ------------------------------------------------------------------ generate

    /**
     * Raises a link and, when recipients are supplied, emails it.
     *
     * @param recipients  addresses to send to. Internal users and external contacts are the same
     *                    thing here: an email address, either way.
     * @param sendToType  'Community' or 'Guest'. Anything else, including null/blank, is treated
     *                    as 'Guest' - the flow this parameter did not exist for, unchanged.
     * @return the link, the URL, and who it actually reached
     */
    @AuraEnabled
    public static GeneratedLink generateLink(
        Id recordId, Decimal amount, String currencyCode, Integer validDays,
        List<String> recipients, String message, String sendToType
    ) {
        return raiseLink(recordId, amount, currencyCode, validDays, recipients, message, sendToType, null);
    }

    /**
     * The same link, quoted as instalments.
     *
     * Deliberately the same code path as generateLink and not a parallel one: an EMI link is an
     * ordinary one-time link that carries a repayment plan, so the token, the expiry, the audience
     * handling, Payer_Account__c, the site URL and the email are all the behaviour generateLink
     * already has and none of it is reimplemented here. The only differences are the Payment_Type__c
     * it is stamped with and the five EMI_ fields the checkout reads back.
     *
     * THE LINK IS RAISED FOR THE TOTAL PAYABLE, NOT THE PRINCIPAL
     *   `amount` is what is being asked for before interest; the plan is quoted on it, and the
     *   Payment_Request__c is then raised for plan.totalPayable, because that - principal plus
     *   interest - is what the payer owes under the plan and therefore what the link collects. The
     *   sum the plan was quoted on is kept in EMI_Principal_Amount__c, since it is the only thing
     *   the interest can be stated against once Amount__c holds the total.
     *
     *   For a No-Cost EMI the two are the same number, which is what No-Cost means.
     *
     *   Still one payment. The instalments are the plan the payer was quoted and what the checkout
     *   displays; collecting them month by month needs a schedule or a subscription behind it and
     *   is a different feature from this one.
     *
     * @param months      one of PayForceEmiCalculator.TENURES.
     * @param annualRate  annual interest in percent. Ignored when noCost is true.
     * @param noCost      split the principal evenly and charge no interest.
     */
    @AuraEnabled
    public static GeneratedLink generateEmiLink(
        Id recordId, Decimal amount, String currencyCode, Integer validDays,
        List<String> recipients, String message, String sendToType,
        Integer months, Decimal annualRate, Boolean noCost
    ) {
        // Quoted before anything is written, so a plan that cannot be quoted raises no link at all.
        PayForceEmiCalculator.Plan plan = PayForceEmiCalculator.quote(amount, months, annualRate, noCost);
        // The total, not the principal - see the method header.
        return raiseLink(
            recordId, plan.totalPayable, currencyCode, validDays, recipients, message, sendToType, plan
        );
    }

    /**
     * Everything both entry points do. A null plan is an ordinary link and behaves exactly as
     * generateLink always has - the plan is only ever read to add to what is stored, never to change
     * it.
     */
    private static GeneratedLink raiseLink(
        Id recordId, Decimal amount, String currencyCode, Integer validDays,
        List<String> recipients, String message, String sendToType, PayForceEmiCalculator.Plan plan
    ) {
        if (amount == null || amount <= 0) {
            throw new AuraHandledException('Enter an amount greater than zero.');
        }
        if (recordId != null) {
            Decimal remaining = currentMappedAmount(recordId);
            /*
             * Only ever narrows what a mapped record allows, never invents a rule for one that
             * has no mapping at all - a record with nothing configured has nothing to check
             * against, exactly as it always has.
             */
            if (remaining != null && amount > remaining) {
                throw new AuraHandledException(
                    'This link asks for ' + amount.setScale(2, System.RoundingMode.HALF_UP) +
                        ', more than the ' + remaining.setScale(2, System.RoundingMode.HALF_UP) +
                        ' still owed on this record. Lower the amount, or update the record\'s own ' +
                        'amount first.'
                );
            }
        }

        Merchant__c merchant = defaultMerchant();
        if (merchant == null) {
            throw new AuraHandledException('No merchant is set up yet. Finish the Configuration Hub first.');
        }

        /*
         * Zero means the caller chose "no limit"; null or negative means the caller chose
         * nothing. Those are different intentions and only the second gets the default window.
         * A link with no expiry is still bounded: Max_Allowed_Uses__c below is 1, so it is spent
         * the moment it is used, and the checkout already reads a null Expiry_Date__c as never
         * expired rather than as immediately invalid.
         */
        Integer days = (validDays == null || validDays < 0) ? mappedValidDays(recordId) : validDays;
        /*
         * An EMI plan is settled instalment by instalment, sometimes months apart, and the payer
         * has to be able to reach the same link for instalment 6 that they used for instalment 1 -
         * whatever the mapped window says, and regardless of what a caller passed in. Overriding
         * here, after the mapped-or-caller value is resolved above, means neither the Config Hub
         * setting nor a future caller forgetting this rule can put a date on an EMI link. What
         * still closes it is Max_Allowed_Uses__c below - one use per instalment - once every
         * instalment is paid.
         */
        if (plan != null) {
            days = 0;
        }
        String code = String.isBlank(currencyCode) ? DEFAULT_CURRENCY : currencyCode.trim().toUpperCase();
        Datetime expires = (days == 0) ? null : System.now().addDays(days);

        /*
         * Community is the only type that changes anything below. Guest - including null/blank,
         * the value every existing caller sends - falls straight through to the behaviour this
         * parameter did not exist for.
         */
        Boolean isCommunity = 'Community'.equalsIgnoreCase(sendToType);
        String userType = isCommunity ? 'Community' : 'Guest';

        Payment_Request__c request = new Payment_Request__c(
            Merchant__c = merchant.Id,
            Amount__c = amount.setScale(2, System.RoundingMode.HALF_UP),
            Due_Date__c = (expires == null) ? null : expires.date(),
            Message__c = message,
            Status__c = 'Draft',
            Delivery_Channel__c = 'Email',
            Payment_Type__c = (plan == null) ? PAYMENT_TYPE_GENERATE_LINK : PAYMENT_TYPE_EMI
        );
        if (plan != null) {
            /*
             * The quoted figures, stored rather than left to be recalculated. The checkout renders
             * these exact numbers, so a later change to the rate, the tenures on offer or the
             * rounding rule cannot silently restate a plan a payer has already been sent.
             *
             * EMI_Months__c is the field the checkout tests for: null means an ordinary link and no
             * breakdown, which is every link raised before this existed and every one raised by
             * generateLink since.
             */
            /*
             * Amount__c above is already plan.totalPayable - raiseLink was called with it - so the
             * principal is recorded here rather than lost. The interest the checkout shows is the
             * difference between the two, and there is nothing to take the difference from without
             * this.
             */
            request.EMI_Principal_Amount__c = plan.principal;
            request.EMI_Months__c = plan.months;
            request.EMI_Interest_Rate__c = plan.annualInterestRate;
            request.EMI_Monthly_Amount__c = plan.monthlyAmount;
            request.EMI_Total_Payable__c = plan.totalPayable;
            request.EMI_No_Cost__c = plan.noCost;
        }
        if (recordId != null) {
            request.Related_Record_Id__c = String.valueOf(recordId);
            /*
             * The same record again, this time as something with a name on it.
             *
             * Related_Record_Id__c is an 18 character id and nothing else, so every screen that
             * wants to say what a payment was for has to either show that id or go and read the
             * record - and reading it is the thing that does not scale. It needs access to whatever
             * object was used, which grows with every object the feature supports, and an external
             * payer has none of it.
             *
             * Source_Record__c is the snapshot that ends that: name and object taken once, here,
             * where the user raising the link demonstrably can see the record. Nothing downstream
             * reads the source object again. Adding Opportunity, Quote or anything else costs no
             * schema, no sharing and no permission, because none of them are ever queried.
             */
            request.Related_Record__c = sourceRecordFor(recordId, merchant.Id);
        }
        /*
         * Stored only for Community, so a Guest link - Recipient_Email__c left null - is written
         * exactly as it always was. The Experience Cloud site reads this alongside
         * Recipient_User_Type__c below to decide whether the checkout it serves requires login.
         */
        if (recipients != null && !recipients.isEmpty()) {
            for (String r : recipients) {
                if (String.isNotBlank(r) && r.contains('@') && !r.contains(';')) {
                    request.Recipient_Email__c = r.trim();
                    break;
                }
            }
        }
        /*
         * Who the payment belongs to, as an account rather than an address.
         *
         * A Customer Community licence reaches no record on its own - not through sharing rules,
         * not through Apex managed sharing, and not through `without sharing` Apex either, which
         * is why a payer with a perfectly good token was being told their link was invalid. The
         * supported route for that licence is a Sharing Set, and a Sharing Set matches on a lookup
         * to the payer's own account. This is that lookup.
         *
         * Guest links leave it null: there is no account behind an address that was never asked to
         * sign in, and nothing for a Sharing Set to match.
         */
        Id payerAccountId = isCommunity ? payerAccountFor(recipients) : null;
        request.Payer_Account__c = payerAccountId;
        insert request;

        String token = newToken();
        Payment_Link__c link = new Payment_Link__c(
            Merchant__c = merchant.Id,
            Payment_Request__c = request.Id,
            Link_Token__c = token,
            Link_Token_URL__c = checkoutUrl(merchant.Id, token, recordId, userType),
            Expiry_Date__c = expires,
            /*
             * One use per instalment for a plan, one use full stop for everything else.
             *
             * A payer settling instalments one at a time comes back to the same link, and
             * PayForceCheckoutController.invalidReasonFor spends it once Use_Count__c reaches this
             * ceiling - at DEFAULT_MAX_USES the second instalment would be refused as an already
             * used link. The ceiling still closes the link once the plan is fully paid, which is
             * the same guarantee it gives an ordinary one.
             */
            Max_Allowed_Uses__c = (plan == null) ? DEFAULT_MAX_USES : plan.months,
            Use_Count__c = 0,
            Status__c = 'Active',
            Delivery_Channel__c = 'Email',
            Recipient_User_Type__c = userType,
            // Same account as the request. Both objects carry it because a Sharing Set is declared
            // per object, and the checkout reads both.
            Payer_Account__c = payerAccountId,
            Site_Configuration__c = activeSiteConfigId(merchant.Id)
        );
        insert link;

        GeneratedLink out = new GeneratedLink();
        out.paymentLinkId = link.Id;
        out.paymentRequestId = request.Id;
        out.token = token;
        out.url = link.Link_Token_URL__c;
        out.amount = request.Amount__c;
        out.currencyCode = code;
        out.expiresOn = expires;

        // Records are committed; only now is it safe to tell anyone the link exists.
        if (recipients != null && !recipients.isEmpty()) {
            deliver(out, request, merchant, recipients, message);
        } else {
            out.deliveryNote = 'Nothing was sent. Copy the link and share it yourself.';
        }
        return out;
    }

    // ------------------------------------------------------------------ resend

    /**
     * Re-sends the email for an already-raised link - same token, amount and expiry, to the same
     * recipients - for the one thing "I didn't get the email" needs.
     *
     * Nothing is inserted. No new Payment_Request__c, no new Payment_Link__c: this reads the two
     * records generateLink already wrote and calls the same deliver() a second time, so
     * Transactions gains no row and its count does not move.
     *
     * @param recipients the addresses to send to - normally exactly what GeneratedLink.sentTo
     *                    reported the first time, so a resend reaches who the original send did.
     */
    @AuraEnabled
    public static String resendLink(Id paymentRequestId, List<String> recipients) {
        if (paymentRequestId == null) {
            throw new AuraHandledException('Nothing to resend.');
        }

        List<Payment_Request__c> requests = [
            SELECT Id, Amount__c, Message__c, Recipient_Email__c, Merchant__c, Merchant__r.Name,
                   Merchant__r.Default_Currency__c, Payment__r.Currency__c
            FROM Payment_Request__c
            WHERE Id = :paymentRequestId
            WITH USER_MODE
            LIMIT 1
        ];
        if (requests.isEmpty()) {
            throw new AuraHandledException('That payment request no longer exists.');
        }
        Payment_Request__c request = requests[0];

        List<String> targetRecipients = (recipients == null) ? new List<String>() : new List<String>(recipients);
        if (targetRecipients.isEmpty() && String.isNotBlank(request.Recipient_Email__c)) {
            for (String addr : request.Recipient_Email__c.split(';')) {
                if (String.isNotBlank(addr)) {
                    targetRecipients.add(addr.trim());
                }
            }
        }
        if (targetRecipients.isEmpty()) {
            throw new AuraHandledException('No recipient email was saved on this payment request.');
        }

        List<Payment_Link__c> links = [
            SELECT Id, Link_Token_URL__c, Expiry_Date__c
            FROM Payment_Link__c
            WHERE Payment_Request__c = :paymentRequestId
            ORDER BY CreatedDate DESC
            LIMIT 1
        ];
        if (links.isEmpty()) {
            throw new AuraHandledException('No link was found to resend.');
        }
        Payment_Link__c link = links[0];

        GeneratedLink out = new GeneratedLink();
        out.paymentLinkId = link.Id;
        out.paymentRequestId = request.Id;
        out.url = link.Link_Token_URL__c;
        out.amount = request.Amount__c;
        out.currencyCode = currencyOf(request);
        out.expiresOn = link.Expiry_Date__c;

        // A read-only stand-in: deliver() only ever reads merchant.Name off it.
        Merchant__c merchant = new Merchant__c(Id = request.Merchant__c, Name = request.Merchant__r.Name);
        deliver(out, request, merchant, targetRecipients, request.Message__c);
        return out.deliveryNote;
    }

    // ------------------------------------------------------------------ scheduled fulfilment

    /**
     * Turns an already-Scheduled Payment_Request__c into a live link, called by
     * PayForceScheduledLinkJob at the exact moment its own one-time job fires.
     *
     * Reuses every private helper generateLink uses to mint a link - newToken, checkoutUrl,
     * activeSiteConfigId - so a scheduled link and an on-demand link are built exactly the same
     * way and land the payer on the same checkout. The one real difference: no new
     * Payment_Request__c is inserted here, because PayForceScheduledPaymentService already created
     * one the moment the payment was scheduled - this only mints the link and moves it to Sent.
     *
     * No recipients are ever passed to deliver() here. The Schedule Payment modal has no "send to"
     * field - only Amount, a date and time, and a description - so nothing is ever captured to send
     * it to. The link becomes available to copy from the Transactions tab, exactly like a link
     * generated on demand with no recipients typed in.
     *
     * UPDATE - Recipient_Email__c
     *   The Schedule Payment modal now also asks for an email address, stored on the request at
     *   schedule time. When present, this reuses the same deliver() helper generateLink uses, so a
     *   scheduled link and an on-demand link are emailed with the exact same subject/body and Sent
     *   bookkeeping. When absent - older requests scheduled before the field existed - the link
     *   still generates and simply waits to be copied, same as before.
     *
     * IDEMPOTENT. If the request is no longer Scheduled - cancelled, or somehow already fulfilled -
     * this does nothing and returns null, rather than minting a second link for one ask. A missing
     * or deleted request is treated the same way: there is nothing left to act on.
     */
    public static GeneratedLink fulfillScheduledRequest(Id requestId) {
        List<Payment_Request__c> found = [
            SELECT Id, Merchant__c, Amount__c, Related_Record_Id__c, Status__c, Message__c, Recipient_Email__c
            FROM Payment_Request__c
            WHERE Id = :requestId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            return null;
        }
        Payment_Request__c request = found[0];
        if (request.Status__c != 'Scheduled') {
            return null;
        }

        Id recordId = String.isBlank(request.Related_Record_Id__c) ? null : Id.valueOf(request.Related_Record_Id__c);
        // The window the admin set for this record's object, the same one an on-demand link gets.
        Datetime expires = System.now().addDays(mappedValidDays(recordId));
        String token = newToken();

        /*
         * A scheduled link is an emailed link like any other, and is stamped exactly as generateLink
         * stamps one.
         *
         * It was not, and the difference was invisible until someone tried to pay one: the audience
         * was hardcoded to Guest and no account was recorded, so the payer signed in, the Sharing
         * Set had nothing to match them against, and a link that was minted for them told them it
         * was not available to their account. Scheduling a payment is a decision about *when* to
         * ask, not about who may pay or how they reach it.
         *
         * The recipient address is stored joined by ';' the way generateLink stores it, so it is
         * split back out before the account is resolved.
         */
        List<String> recipients = String.isBlank(request.Recipient_Email__c)
            ? new List<String>()
            : request.Recipient_Email__c.split(';');
        Id payerAccountId = payerAccountFor(recipients);

        /*
         * Community when the recipient is a Contact this org knows, because only then is there an
         * account for a Sharing Set to match and an Experience Cloud user who could sign in. An
         * address belonging to nobody stays Guest, which is what it was before and is honest about
         * what it can do.
         */
        String userType = (payerAccountId == null) ? 'Guest' : 'Community';

        Id sourceRecordId = (recordId == null) ? null : sourceRecordFor(recordId, request.Merchant__c);
        if (payerAccountId != null || sourceRecordId != null) {
            // Written before the link so a failure here cannot leave a link pointing at a request
            // that never learned who it was for.
            update new Payment_Request__c(
                Id = request.Id,
                Payer_Account__c = payerAccountId,
                Related_Record__c = sourceRecordId
            );
        }

        Payment_Link__c link = new Payment_Link__c(
            Merchant__c = request.Merchant__c,
            Payment_Request__c = request.Id,
            Link_Token__c = token,
            Link_Token_URL__c = checkoutUrl(request.Merchant__c, token, recordId, userType),
            Expiry_Date__c = expires,
            Max_Allowed_Uses__c = DEFAULT_MAX_USES,
            Use_Count__c = 0,
            Status__c = 'Active',
            Delivery_Channel__c = 'Email',
            Recipient_User_Type__c = userType,
            Payer_Account__c = payerAccountId,
            Site_Configuration__c = activeSiteConfigId(request.Merchant__c)
        );
        insert link;

        GeneratedLink out = new GeneratedLink();
        out.paymentLinkId = link.Id;
        out.paymentRequestId = request.Id;
        out.token = token;
        out.url = link.Link_Token_URL__c;
        out.amount = request.Amount__c;
        out.currencyCode = DEFAULT_CURRENCY;
        out.expiresOn = expires;

        if (String.isNotBlank(request.Recipient_Email__c)) {
            // deliver() sets Status__c to 'Sent' and Sent_Date__c itself on a successful send, and
            // fills in out.sentTo/out.deliveryNote - the same as the on-demand path.
            Merchant__c merchant = new Merchant__c(Id = request.Merchant__c, Name = merchantName(request.Merchant__c));
            deliver(out, request, merchant, new List<String>{ request.Recipient_Email__c }, request.Message__c);
        } else {
            update new Payment_Request__c(Id = request.Id, Status__c = 'Sent', Sent_Date__c = System.now());
            out.deliveryNote = 'Scheduled link generated. Copy it from Transactions and share it yourself.';
        }

        PayForceAuditLogger.log(
            'Update',
            request.Id,
            'Payment_Request__c',
            'Scheduled payment request ' + request.Id + ' reached its scheduled time and its link was ' +
                'generated automatically, expiring ' + expires.format('d MMMM yyyy, h:mm a') + '.' +
                (String.isNotBlank(out.deliveryNote) ? ' ' + out.deliveryNote : '')
        );
        return out;
    }

    /** Merchant name for the email subject/body when fulfilling a scheduled request off just its Id. */
    private static String merchantName(Id merchantId) {
        for (Merchant__c m : [SELECT Name FROM Merchant__c WHERE Id = :merchantId LIMIT 1]) {
            return m.Name;
        }
        return '';
    }

    // ------------------------------------------------------------------ delivery

    /**
     * Emails the link. Internal users and external payers are treated identically on purpose: the
     * token is the credential, so the recipient list is just a list of addresses and nothing about
     * the link changes depending on who is on it.
     */
    private static void deliver(
        GeneratedLink out, Payment_Request__c request, Merchant__c merchant,
        List<String> recipients, String message
    ) {
        List<String> clean = new List<String>();
        for (String r : recipients) {
            if (String.isNotBlank(r) && r.contains('@')) {
                clean.add(r.trim());
            }
        }
        if (clean.isEmpty()) {
            out.deliveryNote = 'No usable email address was supplied, so nothing was sent.';
            return;
        }

        String subject = 'Payment request from ' + merchant.Name;
        String body =
            'Hello,\n\n' +
            merchant.Name + ' has requested a payment of ' +
            out.currencyCode + ' ' + out.amount.setScale(2).format() + '.\n\n' +
            (String.isBlank(message) ? '' : message + '\n\n') +
            'Pay securely here:\n' + out.url + '\n\n' +
            (out.expiresOn == null
                ? 'This link can be used once.\n\n'
                : 'This link expires on ' + out.expiresOn.format('d MMMM yyyy, h:mm a') +
                  ' and can be used once.\n\n') +
            'If you were not expecting this, you can ignore it. No card details are ever stored by ' +
            merchant.Name + '.\n';

        Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
        email.setToAddresses(clean);
        email.setSubject(subject);
        email.setPlainTextBody(body);
        email.setSaveAsActivity(false);

        try {
            List<Messaging.SendEmailResult> results =
                Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ email }, false);
            if (!results.isEmpty() && results[0].isSuccess()) {
                out.sentTo = clean;
                out.deliveryNote = 'Sent to ' + String.join(clean, ', ') + '.';
                update new Payment_Request__c(Id = request.Id, Status__c = 'Sent', Sent_Date__c = System.now());
            } else {
                String reason = (results.isEmpty() || results[0].getErrors().isEmpty())
                    ? 'the platform rejected it'
                    : results[0].getErrors()[0].getMessage();
                out.deliveryNote = 'The link was created but the email did not go out: ' + reason +
                    ' Copy the link and send it yourself.';
            }
        } catch (Exception e) {
            // The link is real and saved. Reporting the send failure without losing the link is the
            // whole point of sending after the commit.
            out.deliveryNote = 'The link was created but the email did not go out: ' + e.getMessage() +
                ' Copy the link and send it yourself.';
        }
    }

    // ------------------------------------------------------------------ helpers

    /** 256 bits of platform randomness, hex encoded. Nothing about the record is recoverable from it. */
    private static String newToken() {
        return EncodingUtil.convertToHex(Crypto.generateAesKey(TOKEN_BYTES * 8));
    }

    /**
     * Where the payer lands.
     *
     * An Experience Cloud site is preferred because that is the only address an external payer can
     * reach without a licence. When none is configured the link falls back to the internal checkout
     * tab, which still works for staff testing the flow and makes the missing site obvious rather
     * than producing a link that silently goes nowhere.
     */
    private static String checkoutUrl(Id merchantId, String token, Id recordId, String userType) {
        Boolean isCommunity = 'Community'.equalsIgnoreCase(userType);
        for (Site_Configuration__c site : [
            SELECT Site_URL__c FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE AND Site_URL__c != NULL
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ]) {
            /*
             * What the admin typed in the Config Hub is the ROOT of the Experience site, and the
             * page each audience needs is addressed from there.
             *
             * An earlier build appended nothing for Guest, on the reasoning that the address in the
             * Config Hub should be the address in the link. That reasoning holds only while Guest is
             * the sole audience: Community appends COMMUNITY_LANDING_PATH to the same value, so the
             * one field had to be the site root and the checkout page simultaneously. It cannot be
             * both, and Guest was the audience left pointing at whatever the root happens to serve -
             * here the My Payments page, which has no way to take a payment.
             */
            String base = site.Site_URL__c.trim().removeEnd('/');
            if (!base.startsWithIgnoreCase('http')) {
                base = 'https://' + base;
            }
            /*
             * Both audiences land on the same public page, and the query string is what tells them
             * apart: audience=community is present for one and absent for the other.
             *
             * Neither can be sent straight to Checkout, for opposite reasons. Checkout requires
             * authentication by deliberate decision, so an unauthenticated Community payer would
             * hit the platform's own login gate before Checkout's component ever loaded, and that
             * gate's post-login redirect does not reliably restore a query string (confirmed by
             * inspecting the actual network requests, not assumed) - the landing page stashes the
             * token first so there is nothing left for the round trip to lose. A Guest would hit
             * the same gate and simply be stuck at a login they have no account for, which is a
             * worse answer than telling them plainly where the feature stands.
             *
             * LANDING_PATH is public and touches no Salesforce data - it reads the query string and
             * nothing else - so it needs no Guest sharing and no Guest Apex access to render either
             * outcome. See payforceLinkLanding.
             */
            return base + LANDING_PATH + '?' + linkQuery(token, recordId, isCommunity);
        }
        /*
         * No site configured. The internal tab still works for staff testing the flow, and being
         * obviously an org URL is the point - it makes the missing site visible rather than
         * minting a link that silently goes nowhere.
         */
        return URL.getOrgDomainUrl().toExternalForm() +
            '/lightning/n/GatewayForce__PayForce_Checkout?c__linkToken=' + token +
            (recordId == null ? '' : '&c__id=' + recordId) +
            (isCommunity ? '&c__audience=community' : '');
    }

    /**
     * The query the checkout page reads: which record, and the credential for it.
     *
     * id says which record the payer is paying for, and the checkout shows that record's details.
     * t is what actually authorises the page. Those are deliberately two different things - a
     * Salesforce record id is not a secret. It travels in exports, reports and internal URLs, and
     * ids near a known one are trivially guessable, so a link carrying only an id would let anyone
     * who has ever seen one read the payment behind it. The token is 256 random bits and is the
     * only thing this page trusts.
     */
    private static String linkQuery(String token, Id recordId, Boolean isCommunity) {
        String query = (recordId == null) ? '' : 'id=' + EncodingUtil.urlEncode(String.valueOf(recordId), 'UTF-8') + '&';
        query += 't=' + EncodingUtil.urlEncode(token, 'UTF-8');
        if (isCommunity) {
            query += '&audience=community';
        }
        return query;
    }

    /**
     * The Source_Record__c standing for a business record, made once and reused after that.
     *
     * Deliberately knows nothing about which object it was handed. The id says its own type, and
     * the describe says whether that type has a Name to read, so Account, Opportunity, Quote and a
     * custom object all travel the same path. An object with no Name field - Case and the activity
     * objects, among others - simply produces a snapshot without one, which is still better than no
     * snapshot at all: the object and the id are recorded either way.
     *
     * Never throws. A snapshot is a convenience for reading a table later, and no one should lose a
     * payment link because the name behind it could not be read.
     *
     * @return the snapshot's id, or null when one could not be made.
     */
    private static Id sourceRecordFor(Id recordId, Id merchantId) {
        String key = String.valueOf(recordId);
        try {
            for (Source_Record__c existing : [
                SELECT Id FROM Source_Record__c WHERE Salesforce_Record_Id__c = :key LIMIT 1
            ]) {
                return existing.Id;
            }

            String objectName = recordId.getSObjectType().getDescribe().getName();
            Source_Record__c snapshot = new Source_Record__c(
                Salesforce_Record_Id__c = key,
                Object_API_Name__c = objectName,
                Merchant__c = merchantId,
                Name__c = nameOf(recordId, objectName)
            );
            insert snapshot;
            return snapshot.Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceLinkService could not snapshot ' + key + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            return null;
        }
    }

    /** The record's own Name, for the objects that have one. Null for the ones that do not. */
    private static String nameOf(Id recordId, String objectName) {
        if (!recordId.getSObjectType().getDescribe().fields.getMap().containsKey('Name')) {
            return null;
        }
        for (SObject record : Database.query(
            'SELECT Name FROM ' + String.escapeSingleQuotes(objectName) + ' WHERE Id = :recordId LIMIT 1'
        )) {
            return String.valueOf(record.get('Name'));
        }
        return null;
    }

    /**
     * The account behind a Community recipient, found through their Contact.
     *
     * An Experience Cloud user is always a Contact on an Account, so the address the link is sent
     * to is enough to name the account without asking the caller for it. Addresses are tried in
     * order and the first one that resolves wins - a link sent to several people is a link for one
     * payment, and the Sharing Set only needs one account to match.
     *
     * Returns null when nothing resolves. That is not an error: it means the recipient is not a
     * Contact in this org, so no Experience Cloud user could open the link anyway, and a null
     * lookup says exactly that to whoever looks at the record.
     */
    private static Id payerAccountFor(List<String> recipients) {
        if (recipients == null || recipients.isEmpty()) {
            return null;
        }
        Set<String> addresses = new Set<String>();
        for (String recipient : recipients) {
            if (String.isNotBlank(recipient) && recipient.contains('@')) {
                addresses.add(recipient.trim());
            }
        }
        if (addresses.isEmpty()) {
            return null;
        }
        Map<String, Id> accountByAddress = new Map<String, Id>();
        for (Contact contact : [
            SELECT Email, AccountId FROM Contact WHERE Email IN :addresses AND AccountId != NULL
        ]) {
            accountByAddress.put(contact.Email.toLowerCase(), contact.AccountId);
        }
        for (String recipient : recipients) {
            if (String.isBlank(recipient)) {
                continue;
            }
            Id found = accountByAddress.get(recipient.trim().toLowerCase());
            if (found != null) {
                return found;
            }
        }
        return null;
    }

    private static Id activeSiteConfigId(Id merchantId) {
        for (Site_Configuration__c site : [
            SELECT Id FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ]) {
            return site.Id;
        }
        return null;
    }

    /**
     * The merchant a link belongs to.
     *
     * There is no merchant picker on a record page, so the app has to choose. It prefers a merchant
     * whose active connection names a Named Credential that actually exists, because Is_Active__c
     * alone is a claim rather than a fact: a connection can sit there marked active while pointing
     * at a credential nobody ever created, and a link raised against it would look fine right up
     * until the payer pressed Pay.
     *
     * If nothing qualifies it falls back to the oldest merchant, so the caller still gets a record
     * to attach to and getLinkContext can report the missing gateway instead of returning nothing.
     *
     * Public rather than private because PayForceCashPaymentService has to pick the same merchant
     * this class does. Duplicating the choice there would let a cash payment and a link raised from
     * the same record land on two different merchants.
     */
    public static Merchant__c defaultMerchant() {
        /*
         * Ordered by name, because that is how the Config Hub picks the merchant it configures
         * (getMerchants orders by Name and the hub takes the first). The two have to agree: the
         * hub was ordering by name while this ordered by creation date, so an admin could set a
         * Site URL on one merchant and generate links carrying another merchant's URL - or, as
         * here, no URL at all.
         */
        List<Merchant__c> all = [SELECT Id, Name, Default_Currency__c FROM Merchant__c ORDER BY Name];
        if (all.isEmpty()) {
            return null;
        }

        Set<String> realCredentials = new Set<String>();
        for (NamedCredential nc : [SELECT DeveloperName, NamespacePrefix FROM NamedCredential]) {
            realCredentials.add(nc.DeveloperName);
            if (String.isNotBlank(nc.NamespacePrefix)) {
                realCredentials.add(nc.NamespacePrefix + '__' + nc.DeveloperName);
            }
        }

        Set<Id> usable = new Set<Id>();
        for (Gateway_Connection__c g : [
            SELECT Merchant__c, Named_Credential_API_Name__c
            FROM Gateway_Connection__c
            WHERE Is_Active__c = TRUE AND Named_Credential_API_Name__c != NULL
        ]) {
            if (realCredentials.contains(g.Named_Credential_API_Name__c)) {
                usable.add(g.Merchant__c);
            }
        }

        for (Merchant__c m : all) {
            if (usable.contains(m.Id)) {
                return m;
            }
        }
        return all[0];
    }
}