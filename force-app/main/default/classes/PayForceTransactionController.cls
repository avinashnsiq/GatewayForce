/**
 * PayForceTransactionController
 * -----------------------------
 * Backend for the GatewayForce Transactions list view: a filtered, paged table of Payment__c rows, the
 * four-tile KPI strip above it, and the row-level Capture action.
 *
 * PUBLIC SURFACE
 *   getTransactions(searchTerm, status, methodType, pageNumber, pageSize) -> PayForcePage of TransactionRow
 *   getTransactionKpis()                                                  -> TransactionKpis
 *   captureAuthorizedPayment(paymentId)                                   -> TransactionRow
 *
 * SOQL INJECTION - THE RULE THIS CLASS EXISTS TO GET RIGHT
 *   The search box is the only place in GatewayForce where free text from a browser reaches a query, so
 *   nothing typed by a user is ever concatenated into SOQL here. The WHERE clause is assembled from
 *   compile-time literal fragments only (SEARCH_CLAUSE, STATUS_CLAUSE, METHOD_CLAUSE); every value
 *   travels as a bind variable through Database.queryWithBinds / Database.countQueryWithBinds, so
 *   the parser never sees it as syntax. A term such as
 *
 *       ' OR Name != null OR Name LIKE '
 *
 *   is therefore matched literally against Name, the gateway token and the merchant name, and
 *   returns nothing - which PayForceTransactionControllerTest asserts rather than assumes.
 *
 *   The status and method arguments never reach the query as free text either: each is resolved
 *   against the deployed picklist value set first and rejected by name if it is not a deployed
 *   value, so only one of eight (or one of seven) known constants is ever bound.
 *
 *   String.escapeSingleQuotes is applied to the LIKE term as the contract asks, as a second line of
 *   defence behind the bind. It is inert under a bind variable - the value is data, never parsed -
 *   and it is applied anyway so that the guard survives any future refactor that reaches for
 *   concatenation. SOQL LIKE wildcards typed by the user (% and _) are escaped as well, so the
 *   search box searches for what was typed instead of silently widening to every row.
 *
 * NAMESPACE
 *   The org carries the GatewayForce prefix. Every field read in this class is a direct, statically
 *   compiled field access (payment.Merchant__r.Name), never getPopulatedFieldsAsMap() and never
 *   sObject.get('Field__c') - both of those are keyed GatewayForce__Field__c in this org and a bare
 *   name silently misses. The one dynamic surface is the SOQL string, and the compiler resolves the
 *   prefix in a dynamic query the same way it does in a static one. The aggregate in
 *   getTransactionKpis reads its results through explicit query aliases (statusValue, paymentCount,
 *   totalAmount) rather than through field names, so AggregateResult.get() cannot be tripped by the
 *   prefix either.
 *
 * BULK AND LIMITS
 *   getTransactions issues exactly two queries (one COUNT, one page of rows) whatever the filters.
 *   getTransactionKpis issues exactly one aggregate query. captureAuthorizedPayment issues one
 *   query, one callout and one update, in that order - no DML is pending when the callout goes out.
 *   Nothing in this class queries, updates or calls out from inside a loop.
 *
 * PAGING
 *   pageNumber is 1-based, pageSize is clamped to 1..200 and defaults to 25, and the requested page
 *   is additionally clamped to the last page that holds rows and to the SOQL OFFSET ceiling of 2000.
 *   Without that second clamp a client asking for page 500 would take down the list view with
 *   "maximum SOQL offset allowed is 2000" instead of showing the last page.
 *
 * SECURITY
 *   Reads run through AccessLevel.USER_MODE, so field-level security is enforced on top of sharing:
 *   a user without read on Gateway_Transaction_Token__c cannot pull gateway tokens out through this
 *   endpoint, and the capture update is written in user mode for the same reason. The KPI aggregate
 *   is the one query left in the default mode - it reads only Status__c and Amount__c, both of which
 *   are universally required on the deployed object and therefore carry no field-level security to
 *   enforce, and `with sharing` still scopes which rows it counts.
 *
 *   No card number, CVV or gateway secret is read, written, logged or transmitted anywhere in this
 *   class. The only instrument identifier that appears is the opaque Gateway_Transaction_Token__c
 *   the gateway itself minted.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Every caller is an authenticated internal user looking at
 *   their own merchants' transactions; there is no guest path into this class.
 */
public with sharing class PayForceTransactionController {
    // ================================================================================
    // ROW WRAPPER
    // ================================================================================

    /**
     * One line of the transaction table. Every member is `@AuraEnabled public` per UNIVERSAL RULE 6,
     * including the members PayForcePage erases to Object when it carries them.
     *
     * `currencyCode` rather than `currency` because `currency` is a reserved word in Apex.
     * `capturedDate` is Payment__c.Processed_Date__c - the moment the money actually moved - which
     * is null for a payment that is still Pending, Authorized or Failed.
     */
    public class TransactionRow {
        @AuraEnabled
        public Id id;

        @AuraEnabled
        public String name;

        @AuraEnabled
        public String merchantName;

        @AuraEnabled
        public Decimal amount;

        @AuraEnabled
        public String currencyCode;

        @AuraEnabled
        public String status;

        @AuraEnabled
        public String methodType;

        @AuraEnabled
        public String gatewayName;

        @AuraEnabled
        public String transactionToken;

        @AuraEnabled
        public String relatedReference;

        @AuraEnabled
        public DateTime createdDate;

        @AuraEnabled
        public DateTime capturedDate;

        /**
         * Who paid, best available: the name they typed at checkout, or - when nothing was typed,
         * which is every payment older than this field and any payer who left it blank - the
         * Community account the link was addressed to. Null for a Guest payment where neither is
         * known; the LWC renders that as "—" rather than guessing.
         */
        @AuraEnabled
        public String payerName;

        /**
         * The internal user who generated the payment link this payment went through, or null for
         * anything not raised from a link at all - a cash payment, a recurring charge, a refund's
         * originating payment predating Payment_Link__c below.
         */
        @AuraEnabled
        public String linkCreatedByName;

        /**
         * Builds a row from a Payment__c queried with ROW_FIELDS. Every read below is direct field
         * access, so the GatewayForce prefix is resolved by the compiler; a record queried with a
         * narrower field list would throw SObjectException here, which is why the capture path
         * reuses the same field list rather than writing its own.
         */
        public TransactionRow(Payment__c payment) {
            this.id = payment.Id;
            this.name = payment.Name;
            this.merchantName = (payment.Merchant__r == null) ? null : payment.Merchant__r.Name;
            this.amount = payment.Amount__c;
            this.currencyCode = payment.Currency__c;
            this.status = payment.Status__c;
            this.methodType = payment.Payment_Method_Type__c;
            this.gatewayName = resolveGatewayName(payment);
            this.transactionToken = payment.Gateway_Transaction_Token__c;
            this.relatedReference = resolveRelatedReference(payment);
            this.createdDate = payment.CreatedDate;
            this.capturedDate = payment.Processed_Date__c;
            this.payerName = resolvePayerName(payment);
            this.linkCreatedByName = (payment.Payment_Link__r == null || payment.Payment_Link__r.CreatedBy == null)
                ? null
                : payment.Payment_Link__r.CreatedBy.Name;
        }
    }

    /**
     * The four-tile summary above the table: how many payments sit in each of the four states an
     * operator acts on, and how much money each state represents.
     *
     * Pending, Partially Refunded, Disputed and Voided are deliberately not tiles - they are
     * reachable through the status filter on the table itself, and a strip of eight tiles stops
     * being a summary. A partially refunded payment therefore appears in none of the four counts;
     * the money already returned on it lives on Payment__c.Total_Refunded__c.
     *
     * The figures are all-time, matching the table beneath them. The 30-day window belongs to the
     * dashboard KPIs, not here.
     */
    public class TransactionKpis {
        @AuraEnabled
        public Integer capturedCount;

        @AuraEnabled
        public Decimal capturedAmount;

        @AuraEnabled
        public Integer authorizedCount;

        @AuraEnabled
        public Decimal authorizedAmount;

        @AuraEnabled
        public Integer failedCount;

        @AuraEnabled
        public Decimal failedAmount;

        @AuraEnabled
        public Integer refundedCount;

        @AuraEnabled
        public Decimal refundedAmount;
    }

    /**
     * One refund line inside a transaction's detail panel. A small, deliberately narrow wrapper -
     * an operator opening one payment's detail wants to know what came back and why, not the whole
     * Refund__c record.
     */
    public class RefundRow {
        @AuraEnabled
        public Id id;

        @AuraEnabled
        public Decimal amount;

        @AuraEnabled
        public String status;

        @AuraEnabled
        public String reasonCode;

        @AuraEnabled
        public DateTime processedDate;

        public RefundRow(Refund__c refund) {
            this.id = refund.Id;
            this.amount = refund.Refund_Amount__c;
            this.status = refund.Status__c;
            this.reasonCode = refund.Reason_Code__c;
            this.processedDate = refund.Processed_Date__c;
        }
    }

    /**
     * The full story of one payment: every field the table's row carries, in full rather than
     * truncated for a cell, plus what the row cannot show - the gateway's own decline detail, the
     * payment link this ran through and who created it, the Community account it was addressed to,
     * and any refunds raised against it.
     *
     * A DIFFERENT TYPE FROM TransactionRow, ON PURPOSE
     *   Not a subclass, and not TransactionRow with a few fields bolted on. This class is read once,
     *   when an operator opens a single row, and TransactionRow is read hundreds of times per page
     *   load; keeping them separate means paging through the table never carries a refund subquery
     *   or a gateway error message it does not need, and this class stays free to grow without
     *   widening what every row in the table costs to fetch.
     */
    public class TransactionDetail {
        @AuraEnabled
        public Id id;
        @AuraEnabled
        public String name;
        @AuraEnabled
        public String merchantName;

        /** The merchant's active checkout logo, for the receipt - null when none is configured. */
        @AuraEnabled
        public String merchantLogoUrl;

        /**
         * The merchant's own postal address and contact email, for the printed receipt's letterhead -
         * see PayForceMyPaymentsController.getPaymentDetail, the only caller that currently populates
         * these. Null for every other caller, same as every other optional field on this class.
         */
        @AuraEnabled
        public String merchantAddress;
        @AuraEnabled
        public String merchantContactEmail;

        /** The human-readable Payment Request this payment settled, e.g. "PR-06104". */
        @AuraEnabled
        public String paymentRequestName;

        @AuraEnabled
        public Decimal amount;
        @AuraEnabled
        public String currencyCode;
        @AuraEnabled
        public String status;
        @AuraEnabled
        public String methodType;
        @AuraEnabled
        public String captureType;
        @AuraEnabled
        public String initiationChannel;
        @AuraEnabled
        public String gatewayName;
        @AuraEnabled
        public String transactionToken;
        @AuraEnabled
        public String gatewayResponseCode;
        @AuraEnabled
        public String gatewayErrorMessage;
        @AuraEnabled
        public Decimal totalRefunded;
        @AuraEnabled
        public String relatedReference;
        @AuraEnabled
        public DateTime createdDate;
        @AuraEnabled
        public DateTime capturedDate;

        @AuraEnabled
        public String payerName;

        /** The Community account the link was addressed to, when there is one. Null for a Guest link. */
        @AuraEnabled
        public String payerAccountName;

        @AuraEnabled
        public Id paymentLinkId;
        @AuraEnabled
        public String paymentLinkName;
        @AuraEnabled
        public String paymentLinkToken;
        @AuraEnabled
        public String paymentLinkStatus;
        @AuraEnabled
        public String paymentLinkRecipientType;
        @AuraEnabled
        public String linkCreatedByName;
        @AuraEnabled
        public DateTime linkCreatedDate;

        @AuraEnabled
        public List<RefundRow> refunds = new List<RefundRow>();

        /**
         * Lets a caller outside this class build one field-by-field, for a payer-scoped view that
         * cannot safely run the constructor below - see PayForceMyPaymentsController.getPaymentDetail,
         * which deliberately queries Payment__c without Related_Record__c (a lookup to
         * Source_Record__c, an object no Community licence is ever granted access to). The
         * constructor below reads Related_Record__r unconditionally, which throws SObjectException
         * against a row queried without it - this constructor is how that method avoids needing it.
         */
        public TransactionDetail() {
        }

        /** Built from a Payment__c queried with DETAIL_FIELDS - see that constant for the shape. */
        public TransactionDetail(Payment__c payment) {
            this.id = payment.Id;
            this.name = payment.Name;
            this.merchantName = (payment.Merchant__r == null) ? null : payment.Merchant__r.Name;
            this.merchantLogoUrl = PayForceCheckoutDesign.logoUrlFor(payment.Merchant__c);
            this.amount = payment.Amount__c;
            this.currencyCode = payment.Currency__c;
            this.status = payment.Status__c;
            this.methodType = payment.Payment_Method_Type__c;
            this.captureType = payment.Capture_Type__c;
            this.initiationChannel = payment.Initiation_Channel__c;
            this.gatewayName = resolveGatewayName(payment);
            this.transactionToken = payment.Gateway_Transaction_Token__c;
            this.gatewayResponseCode = payment.Gateway_Response_Code__c;
            this.gatewayErrorMessage = payment.Gateway_Error_Message__c;
            this.totalRefunded = payment.Total_Refunded__c;
            this.relatedReference = resolveRelatedReference(payment);
            this.createdDate = payment.CreatedDate;
            this.capturedDate = payment.Processed_Date__c;
            this.payerName = resolvePayerName(payment);

            if (payment.Payment_Link__r != null) {
                this.payerAccountName = (payment.Payment_Link__r.Payer_Account__r == null)
                    ? null
                    : payment.Payment_Link__r.Payer_Account__r.Name;
                this.paymentLinkId = payment.Payment_Link__r.Id;
                this.paymentLinkName = payment.Payment_Link__r.Name;
                this.paymentLinkToken = payment.Payment_Link__r.Link_Token__c;
                this.paymentLinkStatus = payment.Payment_Link__r.Status__c;
                this.paymentLinkRecipientType = payment.Payment_Link__r.Recipient_User_Type__c;
                this.linkCreatedByName = (payment.Payment_Link__r.CreatedBy == null)
                    ? null
                    : payment.Payment_Link__r.CreatedBy.Name;
                this.linkCreatedDate = payment.Payment_Link__r.CreatedDate;
            }

            if (payment.Refunds__r != null) {
                for (Refund__c refund : payment.Refunds__r) {
                    this.refunds.add(new RefundRow(refund));
                }
            }
        }
    }

    // ================================================================================
    // DEPLOYED PICKLIST VALUES
    // Read from objects/Payment__c/fields/Status__c.field-meta.xml and
    // objects/Payment__c/fields/Payment_Method_Type__c.field-meta.xml. Both are restricted.
    // ================================================================================

    private static final String STATUS_AUTHORIZED = 'Authorized';
    private static final String STATUS_CAPTURED = 'Captured';
    private static final String STATUS_FAILED = 'Failed';
    private static final String STATUS_REFUNDED = 'Refunded';

    private static final Set<String> PAYMENT_STATUSES = new Set<String>{
        'Pending',
        STATUS_AUTHORIZED,
        STATUS_CAPTURED,
        STATUS_FAILED,
        STATUS_REFUNDED,
        'Partially Refunded',
        'Disputed',
        'Voided'
    };

    private static final Set<String> PAYMENT_METHOD_TYPES = new Set<String>{
        'Credit Card',
        'Debit Card',
        'ACH',
        'Apple Pay',
        'Google Pay',
        'PayPal',
        'Bank Transfer'
    };

    // ================================================================================
    // PAGING AND QUERY SHAPE
    // ================================================================================

    private static final Integer DEFAULT_PAGE_SIZE = 25;
    private static final Integer MIN_PAGE_SIZE = 1;
    private static final Integer MAX_PAGE_SIZE = 200;
    private static final Integer FIRST_PAGE_NUMBER = 1;

    /** Platform ceiling on SOQL OFFSET. Asking for more is a runtime QueryException, not an empty page. */
    private static final Integer MAX_QUERY_OFFSET = 2000;

    /** Longest gateway text this class will put in front of a user, so a toast stays a toast. */
    private static final Integer USER_MESSAGE_MAX_LENGTH = 255;

    private static final String PAYMENT_OBJECT_API_NAME = 'Payment__c';

    /** One of the ten values allowed on Audit_Log__c.Event_Type__c. */
    private static final String AUDIT_EVENT_PAYMENT_PROCESSED = 'Payment Processed';

    /**
     * The single field list behind every TransactionRow. Written unprefixed: the org's GatewayForce
     * namespace is resolved by the query compiler exactly as it is for a static query.
     */
    private static final String ROW_FIELDS =
        'Id, Name, Amount__c, Currency__c, Status__c, Payment_Method_Type__c, ' +
        'Gateway_Transaction_Token__c, Processed_Date__c, CreatedDate, ' +
        'Merchant__c, Merchant__r.Name, ' +
        'Gateway_Connection__c, Gateway_Connection__r.Name, Gateway_Connection__r.Gateway_Name__c, ' +
        'Related_Record_Id__c, Related_Record__c, Related_Record__r.Name, Related_Record__r.Name__c, ' +
        'Payer_Name__c, ' +
        'Payment_Link__c, Payment_Link__r.CreatedById, Payment_Link__r.CreatedBy.Name, ' +
        'Payment_Link__r.Payer_Account__c, Payment_Link__r.Payer_Account__r.Name';

    /**
     * ROW_FIELDS plus the columns only the detail panel needs: the full gateway story (capture
     * type, initiation channel, a decline's own code and message, anything refunded back), the
     * link's own identity rather than just who created it, and the refunds raised against this
     * payment. Kept separate from ROW_FIELDS so paging through hundreds of rows for the table does
     * not also fetch a refund subquery for every one of them - the detail panel opens one row at a
     * time and can afford the extra weight that the list cannot.
     */
    private static final String DETAIL_FIELDS =
        ROW_FIELDS +
        ', Capture_Type__c, Initiation_Channel__c, Gateway_Response_Code__c, Gateway_Error_Message__c, ' +
        'Total_Refunded__c, ' +
        'Payment_Link__r.Name, Payment_Link__r.Link_Token__c, Payment_Link__r.Status__c, ' +
        'Payment_Link__r.Recipient_User_Type__c, Payment_Link__r.CreatedDate, ' +
        '(SELECT Id, Refund_Amount__c, Status__c, Reason_Code__c, Processed_Date__c ' +
        ' FROM Refunds__r ORDER BY CreatedDate DESC)';

    /** Newest first, with the payment number as a deterministic tie-break for same-instant rows. */
    private static final String ROW_ORDER_BY = ' ORDER BY CreatedDate DESC, Name DESC';

    // Bind keys. Named constants so a clause fragment and its bind can never drift apart.
    private static final String BIND_SEARCH_PATTERN = 'searchPattern';
    private static final String BIND_STATUS = 'statusFilter';
    private static final String BIND_METHOD_TYPE = 'methodFilter';
    private static final String BIND_ROW_LIMIT = 'rowLimit';
    private static final String BIND_ROW_OFFSET = 'rowOffset';
    private static final String BIND_PAYMENT_ID = 'paymentId';

    // WHERE fragments. Compile-time literals: there is no code path that puts a caller-supplied
    // character into any of these strings.
    private static final String SEARCH_CLAUSE =
        '(Name LIKE :' +
        BIND_SEARCH_PATTERN +
        ' OR Gateway_Transaction_Token__c LIKE :' +
        BIND_SEARCH_PATTERN +
        ' OR Merchant__r.Name LIKE :' +
        BIND_SEARCH_PATTERN +
        ' OR Payer_Name__c LIKE :' +
        BIND_SEARCH_PATTERN +
        ')';
    private static final String STATUS_CLAUSE = 'Status__c = :' + BIND_STATUS;
    private static final String METHOD_CLAUSE = 'Payment_Method_Type__c = :' + BIND_METHOD_TYPE;

    // ================================================================================
    // USER-FACING MESSAGES
    // No apostrophes in any String.format template - MessageFormat treats a single quote as an
    // escape and would swallow the placeholder around it.
    // ================================================================================

    private static final String LIST_FAILED_MESSAGE = 'The transaction list could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String KPIS_FAILED_MESSAGE = 'The transaction summary could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String UNKNOWN_FILTER_TEMPLATE = 'The value "{0}" is not a valid {1} filter. Choose one of: {2}.';

    private static final String PAYMENT_ID_REQUIRED_MESSAGE = 'Select a payment before capturing it.';

    private static final String PAYMENT_NOT_FOUND_MESSAGE = 'That payment no longer exists, or you do not have access to it.';

    private static final String PAYMENT_LOAD_FAILED_MESSAGE = 'That payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String NOT_AUTHORIZED_TEMPLATE = 'Only an Authorized payment can be captured. This payment is {0}.';

    private static final String CAPTURE_DECLINED_PREFIX = 'The gateway did not capture this payment: ';

    private static final String CAPTURE_DECLINED_GENERIC = 'The gateway did not capture this payment, and gave no reason. The payment is still Authorized, so you can try again.';

    private static final String CAPTURE_NOT_RECORDED_MESSAGE = 'The gateway captured this payment, but GatewayForce could not record it. Do not retry the capture - contact your administrator so the payment can be reconciled.';

    // ================================================================================
    // getTransactions
    // ================================================================================

    /**
     * One filtered, sorted, paged page of the transaction table.
     *
     * @param searchTerm  free text matched, case-insensitively, against the payment number, the
     *                    gateway transaction token and the merchant name. Blank means no search.
     *                    Bound, never concatenated - see the SOQL INJECTION note in the header.
     * @param status      one deployed Payment__c.Status__c value, or blank for every status. An
     *                    undeployed value is rejected by name rather than silently returning nothing.
     * @param methodType  one deployed Payment__c.Payment_Method_Type__c value, or blank for every
     *                    method. Rejected the same way.
     * @param pageNumber  1-based. Null, zero or negative becomes page 1; a page past the end of the
     *                    result set, or past the SOQL OFFSET ceiling, is clamped down to the last
     *                    page that can actually be served.
     * @param pageSize    clamped to 1..200. Null becomes 25.
     *
     * @return a PayForcePage whose `records` hold TransactionRow instances and whose `totalCount` is
     *         the size of the whole filtered result set, not of this page.
     *
     * Two queries, always: one COUNT and one page of rows.
     */
    @AuraEnabled(cacheable=true)
    public static PayForcePage getTransactions(
        String searchTerm,
        String status,
        String methodType,
        Integer pageNumber,
        Integer pageSize
    ) {
        // Argument validation runs before the try so that its specific, actionable messages are not
        // rewritten into the generic failure by the handler below.
        String resolvedStatus = canonicalPicklistValue(status, 'status', PAYMENT_STATUSES);
        String resolvedMethodType = canonicalPicklistValue(methodType, 'payment method', PAYMENT_METHOD_TYPES);

        Integer resolvedPageSize = clampPageSize(pageSize);
        Integer requestedPage = (pageNumber == null || pageNumber < FIRST_PAGE_NUMBER) ? FIRST_PAGE_NUMBER : pageNumber;

        Map<String, Object> filterBinds = new Map<String, Object>();
        if (String.isNotBlank(searchTerm)) {
            filterBinds.put(BIND_SEARCH_PATTERN, likePattern(searchTerm));
        }
        if (resolvedStatus != null) {
            filterBinds.put(BIND_STATUS, resolvedStatus);
        }
        if (resolvedMethodType != null) {
            filterBinds.put(BIND_METHOD_TYPE, resolvedMethodType);
        }

        // The clause list is derived from the bind map, so a fragment can never be added without its
        // bind and a bind can never be left unused - Database.queryWithBinds rejects both.
        String whereClause = whereClauseFor(filterBinds);

        try {
            Integer totalCount = Database.countQueryWithBinds(
                'SELECT COUNT() FROM Payment__c' + whereClause,
                filterBinds,
                AccessLevel.USER_MODE
            );

            Integer resolvedPage = clampPageNumber(requestedPage, totalCount, resolvedPageSize);
            Integer rowOffset = (resolvedPage - FIRST_PAGE_NUMBER) * resolvedPageSize;

            Map<String, Object> pageBinds = new Map<String, Object>(filterBinds);
            pageBinds.put(BIND_ROW_LIMIT, resolvedPageSize);
            pageBinds.put(BIND_ROW_OFFSET, rowOffset);

            List<Payment__c> payments = (List<Payment__c>) Database.queryWithBinds(
                'SELECT ' +
                    ROW_FIELDS +
                    ' FROM Payment__c' +
                    whereClause +
                    ROW_ORDER_BY +
                    ' LIMIT :' +
                    BIND_ROW_LIMIT +
                    ' OFFSET :' +
                    BIND_ROW_OFFSET,
                pageBinds,
                AccessLevel.USER_MODE
            );

            // Built as List<Object> from the start: Apex collections are invariant, so a
            // List<TransactionRow> cannot be handed to the PayForcePage constructor.
            List<Object> rows = new List<Object>();
            for (Payment__c payment : payments) {
                rows.add(new TransactionRow(payment));
            }
            return new PayForcePage(rows, totalCount, resolvedPage, resolvedPageSize);
        } catch (Exception e) {
            // UNIVERSAL RULE 5: a raw QueryException never reaches the browser. The diagnosis stays
            // in the debug log; the user gets something they can act on.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceTransactionController.getTransactions failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(LIST_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // getTransactionKpis
    // ================================================================================

    /**
     * Counts and summed amounts for the four states the transaction table headlines: Captured,
     * Authorized, Failed and Refunded.
     *
     * One aggregate query grouped on Status__c fills all eight figures - grouping once and reading
     * four buckets out of the result costs one query where four filtered aggregates would cost four.
     * A state with no rows is reported as zero rather than null, so the tile renders "0" instead of
     * an empty box.
     */
    @AuraEnabled(cacheable=true)
    public static TransactionKpis getTransactionKpis() {
        TransactionKpis kpis = new TransactionKpis();
        kpis.capturedCount = 0;
        kpis.capturedAmount = 0;
        kpis.authorizedCount = 0;
        kpis.authorizedAmount = 0;
        kpis.failedCount = 0;
        kpis.failedAmount = 0;
        kpis.refundedCount = 0;
        kpis.refundedAmount = 0;

        try {
            Map<String, Integer> countByStatus = new Map<String, Integer>();
            Map<String, Decimal> amountByStatus = new Map<String, Decimal>();

            // Explicit aliases, read back by alias. AggregateResult keys taken from a bare field name
            // would carry the GatewayForce prefix in this org; an alias is ours and never does.
            for (AggregateResult row : [
                SELECT Status__c statusValue, COUNT(Id) paymentCount, SUM(Amount__c) totalAmount
                FROM Payment__c
                GROUP BY Status__c
            ]) {
                String statusValue = (String) row.get('statusValue');
                if (statusValue == null) {
                    // Status__c is a required field, so this cannot happen through the UI or the API.
                    // Skipped rather than trusted, because an unkeyable bucket would only corrupt a tile.
                    continue;
                }
                Object summedAmount = row.get('totalAmount');
                Decimal totalForStatus = 0;
                if (summedAmount != null) {
                    totalForStatus = (Decimal) summedAmount;
                }
                countByStatus.put(statusValue, (Integer) row.get('paymentCount'));
                amountByStatus.put(statusValue, totalForStatus);
            }

            kpis.capturedCount = countFor(countByStatus, STATUS_CAPTURED);
            kpis.capturedAmount = amountFor(amountByStatus, STATUS_CAPTURED);
            kpis.authorizedCount = countFor(countByStatus, STATUS_AUTHORIZED);
            kpis.authorizedAmount = amountFor(amountByStatus, STATUS_AUTHORIZED);
            kpis.failedCount = countFor(countByStatus, STATUS_FAILED);
            kpis.failedAmount = amountFor(amountByStatus, STATUS_FAILED);
            kpis.refundedCount = countFor(countByStatus, STATUS_REFUNDED);
            kpis.refundedAmount = amountFor(amountByStatus, STATUS_REFUNDED);
            return kpis;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceTransactionController.getTransactionKpis failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(KPIS_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // getTransactionDetail
    // ================================================================================

    /**
     * Everything one row's "view details" click needs, in one round trip: every field the table
     * shows in full rather than truncated, plus the payer, the payment link this ran through, who
     * created that link, and any refunds raised against it.
     *
     * Cacheable, and safe to be one: this only reads, and USER_MODE means an operator sees exactly
     * what their own profile grants - opening this panel can never show a field, or a related
     * record, that browsing the table itself could not have shown them already.
     */
    @AuraEnabled(cacheable=true)
    public static TransactionDetail getTransactionDetail(Id paymentId) {
        if (paymentId == null) {
            throw auraError(PAYMENT_ID_REQUIRED_MESSAGE);
        }
        try {
            List<Payment__c> found = (List<Payment__c>) Database.queryWithBinds(
                'SELECT ' + DETAIL_FIELDS + ' FROM Payment__c WHERE Id = :' + BIND_PAYMENT_ID + ' LIMIT 1',
                new Map<String, Object>{ BIND_PAYMENT_ID => paymentId },
                AccessLevel.USER_MODE
            );
            if (found.isEmpty()) {
                // Deleted, or filtered out by sharing - the same message either way, exactly as
                // loadPaymentForCapture reasons below: telling an operator which of the two it was
                // tells them a record they cannot see exists.
                throw auraError(PAYMENT_NOT_FOUND_MESSAGE);
            }
            return new TransactionDetail(found[0]);
        } catch (AuraHandledException e) {
            throw e;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceTransactionController.getTransactionDetail failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(PAYMENT_LOAD_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // captureAuthorizedPayment
    // ================================================================================

    /**
     * Settles a payment that is currently holding funds.
     *
     * Order of work, and it matters: load, refuse anything that is not Authorized, call the gateway,
     * and only then write. No DML is pending when the callout goes out, and nothing local is changed
     * for a payment the gateway refused to settle.
     *
     * Not cacheable - it writes (UNIVERSAL RULE 4).
     *
     * WHY A DECLINE IS NOT PERSISTED
     *   An exception thrown out of an @AuraEnabled method rolls the whole request back, so writing
     *   the gateway response code onto the payment and then throwing would discard the write and the
     *   audit row along with it. A decline therefore reports the gateway's reason to the operator,
     *   leaves the payment Authorized so the capture can be retried, and leaves the detail in the
     *   debug log. Nothing is lost: the money did not move, and PayForceGatewayService sends a
     *   deterministic idempotency key, so a retry of the same capture cannot double settle.
     *
     * @return the payment as it now stands, as a TransactionRow, so the caller can refresh one row
     *         instead of re-querying the whole table.
     */
    @AuraEnabled
    public static TransactionRow captureAuthorizedPayment(Id paymentId) {
        if (paymentId == null) {
            throw auraError(PAYMENT_ID_REQUIRED_MESSAGE);
        }

        Payment__c payment = loadPaymentForCapture(paymentId);

        if (payment.Status__c != STATUS_AUTHORIZED) {
            throw auraError(
                String.format(NOT_AUTHORIZED_TEMPLATE, new List<String>{ String.valueOf(payment.Status__c) })
            );
        }

        // Seeded to null deliberately: the only write is inside the try below, and the Apex definite
        // assignment check does not always accept a variable assigned only there.
        PayForceGatewayService.AuthResult result = null;
        try {
            // The merchant, the opaque transaction token and the held amount are all the gateway
            // needs. No instrument data is replayed on a capture.
            result = PayForceGatewayService.capture(
                payment.Merchant__c,
                payment.Gateway_Transaction_Token__c,
                payment.Amount__c
            );
        } catch (PayForceGatewayService.GatewayException e) {
            // No gateway, no named credential, no token, no amount - the platform could not even
            // attempt a request. These messages are already written for a user to read.
            throw auraError(e.getMessage());
        }

        if (result == null || result.success != true) {
            throw auraError(declineMessage(result));
        }

        DateTime capturedAt = System.now();
        try {
            // A fresh, two-field record rather than the queried one: user-mode DML checks field-level
            // security on everything it is handed, and there is no reason to ask for edit access to
            // the gateway token just to stamp a status.
            Database.update(
                new Payment__c(Id = payment.Id, Status__c = STATUS_CAPTURED, Processed_Date__c = capturedAt),
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceTransactionController.captureAuthorizedPayment captured at the gateway but could not record payment ' +
                    payment.Id +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(CAPTURE_NOT_RECORDED_MESSAGE);
        }

        // Keep the in-memory copy in step so the row handed back reflects what was just written,
        // without spending a second query on it.
        payment.Status__c = STATUS_CAPTURED;
        payment.Processed_Date__c = capturedAt;

        // Opaque token and response code only. No card data, no credential, nothing a gateway echoed
        // that has not already been scrubbed by PayForceGatewayService.
        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            payment.Id,
            PAYMENT_OBJECT_API_NAME,
            captureAuditDetail(payment, result)
        );

        return new TransactionRow(payment);
    }

    // ================================================================================
    // QUERY HELPERS
    // ================================================================================

    /** Joins whichever literal fragments the supplied binds call for. Never touches caller text. */
    private static String whereClauseFor(Map<String, Object> binds) {
        List<String> clauses = new List<String>();
        if (binds.containsKey(BIND_SEARCH_PATTERN)) {
            clauses.add(SEARCH_CLAUSE);
        }
        if (binds.containsKey(BIND_STATUS)) {
            clauses.add(STATUS_CLAUSE);
        }
        if (binds.containsKey(BIND_METHOD_TYPE)) {
            clauses.add(METHOD_CLAUSE);
        }
        return clauses.isEmpty() ? '' : ' WHERE ' + String.join(clauses, ' AND ');
    }

    /**
     * Turns a typed search term into a bound LIKE pattern.
     *
     *   1. Trim, so a stray space does not fail every match.
     *   2. String.escapeSingleQuotes, the second line of defence the contract asks for. Inert behind
     *      a bind variable - the value is data and is never parsed as SOQL - and kept so the guard
     *      survives any future refactor that reaches for concatenation.
     *   3. Escape the SOQL LIKE metacharacters, backslash first. This does two jobs. It stops a user
     *      who types "%" from matching every payment in the org, which is a surprising search box
     *      rather than a security hole but is still wrong. And because it runs after step 2, the
     *      backslash escapeSingleQuotes just inserted is doubled into a well-defined literal, so the
     *      pattern handed to LIKE only ever contains the three escape pairs the platform documents:
     *      backslash-backslash, backslash-percent and backslash-underscore. No undefined escape
     *      sequence can reach the query.
     *   4. Wrap in % ... % for a contains match. SOQL LIKE is case-insensitive on text fields, which
     *      is what "matches case-insensitively" in the contract asks for - no UPPER() is needed, and
     *      wrapping the field in a function would kill the index.
     *
     * The cost of step 2 behind a bind is that a literal apostrophe is searched for as backslash
     * apostrophe and will not match a merchant called OBrien with an apostrophe in it. That is the
     * price of the belt-and-braces the contract asks for, and it is paid knowingly.
     */
    private static String likePattern(String searchTerm) {
        String cleaned = String.escapeSingleQuotes(searchTerm.trim());
        cleaned = cleaned.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_');
        return '%' + cleaned + '%';
    }

    /**
     * Resolves a filter argument to the exact value deployed on the restricted picklist.
     *
     * Blank means "no filter" and returns null. Anything else is matched case-insensitively and
     * returned in its deployed casing, so "captured" filters on Captured. A value that is not
     * deployed is rejected here, naming what is legal, rather than being bound into the query and
     * coming back as a silently empty table that looks like missing data.
     */
    private static String canonicalPicklistValue(String supplied, String filterLabel, Set<String> deployedValues) {
        if (String.isBlank(supplied)) {
            return null;
        }
        String trimmed = supplied.trim();
        for (String deployed : deployedValues) {
            if (deployed.equalsIgnoreCase(trimmed)) {
                return deployed;
            }
        }
        List<String> allowed = new List<String>(deployedValues);
        allowed.sort();
        throw auraError(
            String.format(
                UNKNOWN_FILTER_TEMPLATE,
                new List<String>{ trimmed, filterLabel, String.join(allowed, ', ') }
            )
        );
    }

    /** Null becomes the documented default; anything else is pulled into 1..200. */
    private static Integer clampPageSize(Integer pageSize) {
        if (pageSize == null) {
            return DEFAULT_PAGE_SIZE;
        }
        return Math.min(MAX_PAGE_SIZE, Math.max(MIN_PAGE_SIZE, pageSize));
    }

    /**
     * Pulls a requested page down to one that can actually be served.
     *
     * Two ceilings apply. The result set has a last populated page, and SOQL will not accept an
     * OFFSET above 2000 at all - page 500 of a 25-row page size would ask for OFFSET 12475 and throw
     * rather than return nothing.
     *
     * The arithmetic is done in Long because both inputs come from the client: pageNumber * pageSize
     * as Integers overflows to a negative number for large values, which would produce a negative
     * OFFSET and a QueryException. PayForcePage guards the same multiply for the same reason.
     */
    private static Integer clampPageNumber(Integer requestedPage, Integer totalCount, Integer pageSize) {
        Long rows = 0;
        if (totalCount != null && totalCount > 0) {
            rows = totalCount;
        }
        Long rowsPerPage = pageSize;
        Long firstPage = FIRST_PAGE_NUMBER;
        Long maxOffset = MAX_QUERY_OFFSET;

        Long lastPopulatedPage = firstPage;
        if (rows > 0) {
            // Ceiling division without floating point: the last page is short far more often than not.
            lastPopulatedPage = (rows + rowsPerPage - 1) / rowsPerPage;
        }
        Long offsetCeilingPage = (maxOffset / rowsPerPage) + firstPage;

        Long highestServeablePage = Math.min(lastPopulatedPage, offsetCeilingPage);
        Long requested = requestedPage;
        Long resolved = Math.min(requested, highestServeablePage);
        return resolved.intValue();
    }

    /** Loads the one payment a capture is about, with the field list every TransactionRow needs. */
    private static Payment__c loadPaymentForCapture(Id paymentId) {
        List<Payment__c> found = null;
        try {
            found = (List<Payment__c>) Database.queryWithBinds(
                'SELECT ' + ROW_FIELDS + ' FROM Payment__c WHERE Id = :' + BIND_PAYMENT_ID + ' LIMIT 1',
                new Map<String, Object>{ BIND_PAYMENT_ID => paymentId },
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceTransactionController could not load payment ' +
                    paymentId +
                    ' for capture - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(PAYMENT_LOAD_FAILED_MESSAGE);
        }

        if (found.isEmpty()) {
            // Deleted, or filtered out by sharing. The same message either way: telling a user which
            // of the two it was tells them a record they cannot see exists.
            throw auraError(PAYMENT_NOT_FOUND_MESSAGE);
        }
        return found[0];
    }

    // ================================================================================
    // ROW HELPERS
    // ================================================================================

    /**
     * The gateway brand a payment ran through, falling back to the connection record's own name.
     * Gateway_Name__c is the restricted picklist (Stripe, Adyen, ...); Name is the admin's label for
     * the connection, which is the more useful answer when several connections share a brand.
     */
    private static String resolveGatewayName(Payment__c payment) {
        if (payment.Gateway_Connection__r == null) {
            return null;
        }
        if (String.isNotBlank(payment.Gateway_Connection__r.Gateway_Name__c)) {
            return payment.Gateway_Connection__r.Gateway_Name__c;
        }
        return payment.Gateway_Connection__r.Name;
    }

    /**
     * The business record a payment was raised against, as something a human recognises: the source
     * record's own name if GatewayForce captured one, then its Source Key, and only then the raw
     * Related_Record_Id__c, which is an 18-character Id and the last thing worth showing in a table.
     */
    private static String resolveRelatedReference(Payment__c payment) {
        if (payment.Related_Record__r != null) {
            if (String.isNotBlank(payment.Related_Record__r.Name__c)) {
                return payment.Related_Record__r.Name__c;
            }
            if (String.isNotBlank(payment.Related_Record__r.Name)) {
                return payment.Related_Record__r.Name;
            }
        }
        return payment.Related_Record_Id__c;
    }

    /**
     * The best available name for who paid. Payer_Name__c - what the payer actually typed - wins
     * whenever it is there; the fallback is the Community account the link was addressed to, which
     * exists on plenty of payments this field predates. Null when neither is known, which is the
     * honest answer for a Guest payer who left both fields blank.
     */
    private static String resolvePayerName(Payment__c payment) {
        if (String.isNotBlank(payment.Payer_Name__c)) {
            return payment.Payer_Name__c;
        }
        if (payment.Payment_Link__r != null && payment.Payment_Link__r.Payer_Account__r != null) {
            return payment.Payment_Link__r.Payer_Account__r.Name;
        }
        return null;
    }

    private static Integer countFor(Map<String, Integer> countByStatus, String status) {
        Integer rowCount = countByStatus.get(status);
        if (rowCount == null) {
            return 0;
        }
        return rowCount;
    }

    private static Decimal amountFor(Map<String, Decimal> amountByStatus, String status) {
        Decimal amount = amountByStatus.get(status);
        if (amount == null) {
            return 0;
        }
        return amount;
    }

    // ================================================================================
    // CAPTURE HELPERS
    // ================================================================================

    /**
     * Turns a declined AuthResult into one line an operator can act on. The text comes from
     * PayForceGatewayService, which has already masked any PAN-shaped digit run a careless gateway
     * echoed back, and is trimmed here so a JSON error body cannot become a wall of toast.
     */
    private static String declineMessage(PayForceGatewayService.AuthResult result) {
        if (result == null) {
            return CAPTURE_DECLINED_GENERIC;
        }
        String detail = String.isNotBlank(result.errorMessage) ? result.errorMessage : result.responseCode;
        if (String.isBlank(detail)) {
            return CAPTURE_DECLINED_GENERIC;
        }
        return CAPTURE_DECLINED_PREFIX + truncate(detail.trim(), USER_MESSAGE_MAX_LENGTH);
    }

    /** Audit detail for a successful capture. Opaque identifiers only. */
    private static String captureAuditDetail(Payment__c payment, PayForceGatewayService.AuthResult result) {
        String merchantName = (payment.Merchant__r == null) ? 'unknown merchant' : payment.Merchant__r.Name;
        return 'Captured ' +
            String.valueOf(payment.Currency__c) +
            ' ' +
            String.valueOf(payment.Amount__c) +
            ' on payment ' +
            payment.Name +
            ' for ' +
            merchantName +
            ' through ' +
            String.valueOf(resolveGatewayName(payment)) +
            '. Gateway transaction token: ' +
            String.valueOf(payment.Gateway_Transaction_Token__c) +
            '. Gateway response code: ' +
            String.valueOf(result.responseCode) +
            '.';
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null) {
            return null;
        }
        return (value.length() > maxLength) ? value.substring(0, maxLength) : value;
    }

    /**
     * UNIVERSAL RULE 5, in one place.
     *
     * setMessage is called as well as the constructor because AuraHandledException reports
     * "Script-thrown exception" from getMessage() in several contexts otherwise - including inside a
     * test, which would make every message assertion in PayForceTransactionControllerTest vacuous.
     */
    private static AuraHandledException auraError(String message) {
        AuraHandledException error = new AuraHandledException(message);
        error.setMessage(message);
        return error;
    }
}