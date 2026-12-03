/**
 * PayForceRefundController
 * ------------------------
 * Backend for the GatewayForce Refunds view: a filtered, paged table of Refund__c rows and the four
 * actions that move a refund through its lifecycle.
 *
 * PUBLIC SURFACE
 *   getRefunds(searchTerm, status, pageNumber, pageSize) -> PayForcePage of RefundRow
 *   submitRefund(paymentId, amount, reasonCode)          -> RefundRow   (Submitted)
 *   approveRefund(refundId)                              -> RefundRow   (Submitted -> Approved)
 *   denyRefund(refundId, reason)                         -> RefundRow   (Submitted -> Denied)
 *   processRefund(refundId)                              -> RefundRow   (Approved  -> Processed / Refund Failed)
 *   refundPayment(paymentId, refundAmount, reasonCode)    -> RefundRow   (submit + process in one call)
 *
 * THE LIFECYCLE, AND WHY EVERY TRANSITION IS GUARDED
 *   Submitted -> Approved -> Processed
 *   Submitted -> Approved -> Refund Failed
 *   Submitted -> Denied
 *   Nothing else is legal. Refund__c.Status__c is a restricted picklist, so the platform stops an
 *   invented value, but it will happily let Processed go back to Submitted or let a Denied refund be
 *   processed - and processing a refund moves money. Each of the three ops-console action methods
 *   therefore refuses anything that is not in the one status it accepts, naming the status it found
 *   so the operator knows why. The double-process case matters most: processRefund only accepts
 *   Approved, so calling it twice cannot return the money twice.
 *
 * THE GATEWAY CALL, AND THE ONE RULE THAT SHAPES BOTH ENTRY POINTS
 *   PayForceGatewayService.refund() reaches Stripe through the same Named Credential authorize and
 *   capture use. Both processRefund and refundPayment share one private helper, callGateway, so
 *   there is exactly one place that decides how a refund is asked for. Apex refuses a callout once
 *   uncommitted DML is pending in the same transaction, so in both methods the gateway is always
 *   called before the first write - never after.
 *
 *   A DECLINED OR UNREACHABLE GATEWAY IS NOT AN EXCEPTION. It is reported as a normal Refund Failed
 *   row, the same convention PayForceCheckoutController uses for a declined authorisation: the
 *   payment is left exactly as it was, so the same balance can be tried again, and the row itself
 *   says why in the audit trail rather than a toast that vanishes.
 *
 * refundPayment VS THE FOUR-STEP FLOW - WHY BOTH EXIST
 *   submitRefund/approveRefund/denyRefund/processRefund is the ops console: a refund can sit in
 *   Submitted for someone else to approve or deny, and Approval_Threshold_Exceeded__c exists to make
 *   large refunds pause there. refundPayment is the one-click Refund button on a payment's own
 *   record: by product decision it always submits, approves and calls the gateway in the same
 *   request, for any amount - it does not consult the approval threshold, and a refund raised this
 *   way is never left sitting in Submitted or Approved. Both write the same object, through the same
 *   callGateway helper, and both are fully visible afterward from the ops console either way.
 *
 * KNOWN LIMITATION - PENDING REFUNDS DO NOT RESERVE BALANCE
 *   The contract fixes the balance rule as `Payment__c.Amount__c - Payment__c.Total_Refunded__c`, and
 *   Total_Refunded__c is a roll-up summary filtered to Refund__c.Status__c = Processed. Refunds
 *   sitting in Submitted or Approved therefore do not consume the remaining balance, so two refunds
 *   that each fit inside the balance can be raised, approved and processed even though together they
 *   exceed the payment. The rule is implemented exactly as specified rather than tightened here,
 *   because the wording and the refusal message are part of the contract. The approval step is what
 *   stands between that scenario and an over-refund, and every step is audited, so the exposure is
 *   visible. Reserving the balance against pending refunds is a deliberate follow-up, not an
 *   oversight.
 *
 * SOQL INJECTION
 *   The refund search box is free text from a browser, so nothing typed by a user is concatenated
 *   into a query. The WHERE clause is assembled from compile-time literal fragments only, and every
 *   value travels as a bind through Database.queryWithBinds / Database.countQueryWithBinds.
 *   String.escapeSingleQuotes is applied to the LIKE term as a second line of defence exactly as the
 *   contract asks - inert behind a bind, kept so the guard survives a future refactor - and the SOQL
 *   LIKE metacharacters (% and _) are escaped as well so the search box searches for what was typed.
 *   The status argument never reaches the query as free text either: it is resolved against the
 *   deployed picklist value set first and rejected by name if it is not one of the four.
 *
 * NAMESPACE
 *   The org carries the GatewayForce prefix. Every field read here is direct, statically compiled
 *   field access (refund.Payment__r.Merchant__r.Name) - never getPopulatedFieldsAsMap() and never
 *   sObject.get('Field__c'), both of which are keyed GatewayForce__Field__c in this org so a bare
 *   name silently misses. The one dynamic surface is the SOQL string, where the query compiler
 *   resolves the prefix exactly as it does for a static query, so the field list below is written
 *   unprefixed.
 *
 * BULK AND LIMITS
 *   getRefunds issues exactly two queries whatever the filters: one COUNT and one page of rows.
 *   submitRefund issues one query, one insert and one audit row. approveRefund and denyRefund issue
 *   one query and one update each. processRefund issues one query, one update, one re-query of the
 *   parent for the recalculated roll-up, and at most one further update. Each method additionally
 *   resolves the running user's Platform_User__c once, with a single LIMIT 1 query. Nothing in this
 *   class queries, updates or calls out from inside a loop.
 *
 * WHY THE PARENT IS RE-QUERIED IN processRefund
 *   Payment__c.Total_Refunded__c is a roll-up summary of Refund__c.Refund_Amount__c filtered to
 *   Status__c = Processed. It is recalculated by the platform when the child update commits, so the
 *   in-memory parent read before that update is stale by definition. Deciding Refunded versus
 *   Partially Refunded from the stale copy would mark a fully refunded payment as partially refunded
 *   every single time. The value is therefore read back from the database after the child update,
 *   never computed by adding the refund amount to the old total.
 *
 * REQUESTER AND APPROVER
 *   Refund__c.Requester__c and Refund__c.Approver__c are lookups to Platform_User__c, NOT to User.
 *   Each is stamped with the Platform_User__c that mirrors the running Salesforce user, resolved
 *   through Platform_User__c.User__c. An org where the running user has no mirror row simply leaves
 *   the lookup null - attribution is a convenience here, and the authoritative record of who did
 *   what is the Audit_Log__c row PayForceAuditLogger writes, which stamps Actor_User__c from
 *   UserInfo.getUserId() and cannot be null.
 *
 * WHERE THE DENIAL REASON GOES
 *   Refund__c has no field for it - the deployed field list is Approver__c, Gateway_Refund_Id__c,
 *   Payment__c, Processed_Date__c, Reason_Code__c, Refund_Amount__c, Requester__c, Status__c and the
 *   Approval_Threshold_Exceeded__c formula. Reason_Code__c is the reason the refund was ASKED for,
 *   not the reason it was refused, and overwriting it would destroy the payer's stated reason. The
 *   denial reason is therefore recorded in the audit trail, which is where the decision belongs.
 *   A blank reason is accepted rather than refused: the contract names four refusals and this is not
 *   one of them, so adding a fifth would break a caller that the contract says should work.
 *
 * SECURITY
 *   Reads and writes run through AccessLevel.USER_MODE, so field-level security is enforced on top of
 *   sharing. No card number, CVV, expiry or gateway secret is read, written, logged or transmitted
 *   anywhere in this class; the only identifiers that appear are the opaque refund reference and the
 *   record numbers. Nothing a user typed is echoed back into an error message except the values the
 *   class itself validated against a deployed picklist.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Every caller is an authenticated internal user acting on
 *   their own merchants' refunds; there is no guest path into this class.
 *
 * PAGING
 *   pageNumber is 1-based, pageSize is clamped to 1..200 and defaults to 25, and the requested page
 *   is clamped down to the last page that holds rows and to the SOQL OFFSET ceiling of 2000. The
 *   envelope itself is the shared PayForcePage - this class builds rows and hands them over, it does
 *   not define a second page shape. The clamping arithmetic deliberately mirrors
 *   PayForceTransactionController so the two list views page identically; those helpers are private
 *   to that class, and widening another unit's surface to share twenty lines of arithmetic would be
 *   the more expensive coupling.
 */
public with sharing class PayForceRefundController {
    // ================================================================================
    // ROW WRAPPER
    // ================================================================================

    /**
     * One line of the refunds table. Every member is `@AuraEnabled public` per UNIVERSAL RULE 6,
     * including the members PayForcePage erases to Object when it carries them.
     *
     * `originalAmount` is the parent payment's Amount__c, so the table can show what fraction of a
     * payment is being returned without a second round trip. `approvalRequired` is the deployed
     * Approval_Threshold_Exceeded__c formula (Refund_Amount__c > 1000), read rather than recomputed
     * so the UI and the org agree on one threshold. `requestedDate` is CreatedDate - the moment the
     * refund was raised - and `processedDate` stays null until processRefund runs.
     */
    public class RefundRow {
        @AuraEnabled
        public Id id;

        @AuraEnabled
        public String name;

        @AuraEnabled
        public String paymentName;

        @AuraEnabled
        public Id paymentId;

        @AuraEnabled
        public String merchantName;

        @AuraEnabled
        public Decimal refundAmount;

        @AuraEnabled
        public Decimal originalAmount;

        @AuraEnabled
        public String reasonCode;

        @AuraEnabled
        public String status;

        @AuraEnabled
        public Boolean approvalRequired;

        @AuraEnabled
        public DateTime requestedDate;

        @AuraEnabled
        public DateTime processedDate;

        /**
         * Only ever set on a Refund Failed row, in the same request that produced it - never stored
         * on Refund__c itself, so a re-query of an old failure will not carry this. Matches WHERE
         * THE DENIAL REASON GOES in the class header: the gateway's own words belong to the moment
         * of the attempt, not to a field a later screen would show out of context.
         */
        @AuraEnabled
        public String failureReason;

        /**
         * Builds a row from a Refund__c queried with ROW_FIELDS. Every read is direct field access,
         * so the GatewayForce prefix is resolved by the compiler; a record queried with a narrower
         * field list would throw SObjectException here, which is why every path in this class reuses
         * the one field list rather than writing its own.
         *
         * Payment__c is Master-Detail and mandatory, so Payment__r is never null in practice. It is
         * null-checked anyway: a row wrapper that throws would take the whole table down with it.
         */
        public RefundRow(Refund__c refund) {
            this.id = refund.Id;
            this.name = refund.Name;
            this.paymentId = refund.Payment__c;
            this.refundAmount = refund.Refund_Amount__c;
            this.reasonCode = refund.Reason_Code__c;
            this.status = refund.Status__c;
            this.approvalRequired = (refund.Approval_Threshold_Exceeded__c == true);
            this.requestedDate = refund.CreatedDate;
            this.processedDate = refund.Processed_Date__c;

            Payment__c payment = refund.Payment__r;
            if (payment != null) {
                this.paymentName = payment.Name;
                this.originalAmount = payment.Amount__c;
                this.merchantName = (payment.Merchant__r == null) ? null : payment.Merchant__r.Name;
            }
        }
    }

    // ================================================================================
    // DEPLOYED PICKLIST VALUES
    // Read from objects/Refund__c/fields/Status__c.field-meta.xml,
    // objects/Refund__c/fields/Reason_Code__c.field-meta.xml and
    // objects/Payment__c/fields/Status__c.field-meta.xml. All three are restricted.
    // ================================================================================

    private static final String REFUND_SUBMITTED = 'Submitted';
    private static final String REFUND_APPROVED = 'Approved';
    private static final String REFUND_DENIED = 'Denied';
    private static final String REFUND_PROCESSED = 'Processed';
    /** A real gateway attempt that did not succeed. Distinct from Denied, which is a human decision. */
    private static final String REFUND_FAILED = 'Refund Failed';

    private static final Set<String> REFUND_STATUSES = new Set<String>{
        REFUND_SUBMITTED,
        REFUND_APPROVED,
        REFUND_DENIED,
        REFUND_PROCESSED,
        REFUND_FAILED
    };

    private static final Set<String> REFUND_REASON_CODES = new Set<String>{
        'Customer Request',
        'Duplicate Charge',
        'Fraud',
        'Product Not Received',
        'Product Unacceptable',
        'Service Cancelled',
        'Other'
    };

    private static final String PAYMENT_CAPTURED = 'Captured';
    private static final String PAYMENT_REFUNDED = 'Refunded';
    private static final String PAYMENT_PARTIALLY_REFUNDED = 'Partially Refunded';

    /** Payment__c.Payment_Method_Type__c value written by PayForceCashPaymentService. Cash never
     *  carries a Gateway_Transaction_Token__c, so it has nothing for a gateway to refund against -
     *  the refund is booked directly instead of being routed through callGateway. */
    private static final String METHOD_TYPE_CASH = 'Cash';

    // ================================================================================
    // AUDIT
    // Only the ten values allowed on Audit_Log__c.Event_Type__c, confirmed in the
    // PayForceAuditLogger header: Create, Update, Delete, Login, Gateway Config Change,
    // Credential Rotation, Refund Approval, Payment Processed, Webhook Received, Other.
    // ================================================================================

    private static final String AUDIT_EVENT_CREATE = 'Create';
    private static final String AUDIT_EVENT_REFUND_APPROVAL = 'Refund Approval';
    private static final String AUDIT_EVENT_PAYMENT_PROCESSED = 'Payment Processed';

    private static final String REFUND_OBJECT_API_NAME = 'Refund__c';

    // ================================================================================
    // PAGING AND QUERY SHAPE
    // ================================================================================

    private static final Integer DEFAULT_PAGE_SIZE = 25;
    private static final Integer MIN_PAGE_SIZE = 1;
    private static final Integer MAX_PAGE_SIZE = 200;
    private static final Integer FIRST_PAGE_NUMBER = 1;

    /** Platform ceiling on SOQL OFFSET. Asking for more is a runtime QueryException, not an empty page. */
    private static final Integer MAX_QUERY_OFFSET = 2000;

    /** Currency scale on Refund_Amount__c, Payment__c.Amount__c and Total_Refunded__c. */
    private static final Integer MONEY_SCALE = 2;

    /**
     * The single field list behind every RefundRow. Written unprefixed: the org's GatewayForce
     * namespace is resolved by the query compiler exactly as it is for a static query.
     */
    private static final String ROW_FIELDS =
        'Id, Name, Refund_Amount__c, Reason_Code__c, Status__c, Approval_Threshold_Exceeded__c, ' +
        'Processed_Date__c, Gateway_Refund_Id__c, Requester__c, Approver__c, CreatedDate, ' +
        'Payment__c, Payment__r.Name, Payment__r.Amount__c, Payment__r.Currency__c, ' +
        'Payment__r.Status__c, Payment__r.Total_Refunded__c, ' +
        'Payment__r.Merchant__c, Payment__r.Merchant__r.Name, Payment__r.Gateway_Transaction_Token__c, ' +
        'Payment__r.Gateway_Connection__c';

    /** Newest first, with the refund number as a deterministic tie-break for same-instant rows. */
    private static final String ROW_ORDER_BY = ' ORDER BY CreatedDate DESC, Name DESC';

    /** Everything submitRefund needs to decide whether a refund is legal, and to describe it. */
    private static final String PAYMENT_FIELDS =
        'Id, Name, Amount__c, Currency__c, Status__c, Total_Refunded__c, Merchant__c, Merchant__r.Name, ' +
        'Gateway_Transaction_Token__c, Payment_Method_Type__c, Gateway_Connection__c, Gateway_Connection__r.Gateway_Name__c';

    // Bind keys. Named constants so a clause fragment and its bind can never drift apart.
    private static final String BIND_SEARCH_PATTERN = 'searchPattern';
    private static final String BIND_STATUS = 'statusFilter';
    private static final String BIND_ROW_LIMIT = 'rowLimit';
    private static final String BIND_ROW_OFFSET = 'rowOffset';
    private static final String BIND_PAYMENT_ID = 'paymentId';
    private static final String BIND_REFUND_ID = 'refundId';

    // WHERE fragments. Compile-time literals: there is no code path that puts a caller-supplied
    // character into any of these strings.
    private static final String SEARCH_CLAUSE =
        '(Name LIKE :' +
        BIND_SEARCH_PATTERN +
        ' OR Gateway_Refund_Id__c LIKE :' +
        BIND_SEARCH_PATTERN +
        ' OR Payment__r.Name LIKE :' +
        BIND_SEARCH_PATTERN +
        ' OR Payment__r.Merchant__r.Name LIKE :' +
        BIND_SEARCH_PATTERN +
        ')';
    private static final String STATUS_CLAUSE = 'Status__c = :' + BIND_STATUS;

    /** Deployed length of Refund__c.Gateway_Refund_Id__c. */
    private static final Integer GATEWAY_REFUND_ID_MAX_LENGTH = 255;

    /** Longest free text this class copies into an audit row, so one caller cannot flood the trail. */
    private static final Integer AUDIT_REASON_MAX_LENGTH = 500;

    // ================================================================================
    // USER-FACING MESSAGES
    // No apostrophes in any String.format template - MessageFormat treats a single quote as an
    // escape and would swallow the placeholder around it.
    // ================================================================================

    private static final String LIST_FAILED_MESSAGE = 'The refund list could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String UNKNOWN_FILTER_TEMPLATE = 'The value "{0}" is not a valid {1} filter. Choose one of: {2}.';

    private static final String UNKNOWN_REASON_CODE_TEMPLATE = 'The value "{0}" is not a valid refund reason code. Choose one of: {1}.';

    private static final String PAYMENT_ID_REQUIRED_MESSAGE = 'Select a payment before refunding it.';

    private static final String PAYMENT_NOT_FOUND_MESSAGE = 'That payment no longer exists, or you do not have access to it.';

    private static final String PAYMENT_LOAD_FAILED_MESSAGE = 'That payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String NOT_CAPTURED_TEMPLATE = 'Only a Captured payment can be refunded. This payment is {0}.';

    private static final String AMOUNT_REQUIRED_MESSAGE = 'A refund amount greater than zero is required.';

    /** Contract wording, exactly. Do not reword - the refunds LWC and its tests assert on it. */
    private static final String EXCEEDS_BALANCE_TEMPLATE = 'A refund cannot exceed the remaining refundable balance of {0}.';

    private static final String BRAINTREE_FULL_ONLY_TEMPLATE =
        'Braintree refunds are for the full amount only. Refund {0} to return this payment.';

    private static Boolean isBraintree(Payment__c payment) {
        return payment.Gateway_Connection__r != null
            && PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(payment.Gateway_Connection__r.Gateway_Name__c);
    }

    private static final String SUBMIT_FAILED_MESSAGE = 'That refund could not be submitted. Please try again, and contact your administrator if it keeps failing.';

    private static final String REFUND_ID_REQUIRED_MESSAGE = 'Select a refund first.';

    private static final String REFUND_NOT_FOUND_MESSAGE = 'That refund no longer exists, or you do not have access to it.';

    private static final String REFUND_LOAD_FAILED_MESSAGE = 'That refund could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String NOT_SUBMITTED_TEMPLATE = 'Only a Submitted refund can be {0}. This refund is {1}.';

    private static final String NOT_APPROVED_TEMPLATE = 'Only an Approved refund can be processed. This refund is {0}.';

    private static final String DECISION_FAILED_MESSAGE = 'That decision could not be recorded. Please try again, and contact your administrator if it keeps failing.';

    private static final String PROCESS_FAILED_MESSAGE = 'That refund could not be processed. Please try again, and contact your administrator if it keeps failing.';

    private static final String NO_TRANSACTION_TOKEN_MESSAGE =
        'This payment has no gateway transaction to refund against, so nothing can be returned automatically.';

    /** {0} is the gateway's own explanation, already scrubbed of anything sensitive by PayForceStripeAdapter. */
    private static final String GATEWAY_REFUND_FAILED_TEMPLATE = 'The gateway declined the refund: {0}';

    private static final String PAYMENT_NOT_UPDATED_MESSAGE = 'The refund was recorded, but the payment it belongs to could not be updated. Do not process it again - contact your administrator so the payment can be reconciled.';

    private static final String NO_REASON_GIVEN = 'No reason given.';

    // ================================================================================
    // getRefunds
    // ================================================================================

    /**
     * One filtered, sorted, paged page of the refunds table.
     *
     * @param searchTerm free text matched, case-insensitively, against the refund number, the local
     *                   or gateway refund reference, the payment number and the merchant name. Blank
     *                   means no search. Bound, never concatenated - see the header.
     * @param status     one deployed Refund__c.Status__c value (Submitted, Approved, Denied,
     *                   Processed), or blank for every status. An undeployed value is rejected by
     *                   name rather than silently returning an empty table that looks like missing
     *                   data.
     * @param pageNumber 1-based. Null, zero or negative becomes page 1; a page past the end of the
     *                   result set, or past the SOQL OFFSET ceiling, is clamped down to the last page
     *                   that can actually be served.
     * @param pageSize   clamped to 1..200. Null becomes 25.
     *
     * @return a PayForcePage whose `records` hold RefundRow instances and whose `totalCount` is the
     *         size of the whole filtered result set, not of this page.
     *
     * Two queries, always: one COUNT and one page of rows.
     */
    @AuraEnabled(cacheable=true)
    public static PayForcePage getRefunds(String searchTerm, String status, Integer pageNumber, Integer pageSize) {
        // Argument validation runs before the try so its specific, actionable message is not rewritten
        // into the generic failure by the handler below.
        String resolvedStatus = canonicalPicklistValue(status, 'refund status', REFUND_STATUSES);

        Integer resolvedPageSize = clampPageSize(pageSize);
        Integer requestedPage = (pageNumber == null || pageNumber < FIRST_PAGE_NUMBER) ? FIRST_PAGE_NUMBER : pageNumber;

        Map<String, Object> filterBinds = new Map<String, Object>();
        if (String.isNotBlank(searchTerm)) {
            filterBinds.put(BIND_SEARCH_PATTERN, likePattern(searchTerm));
        }
        if (resolvedStatus != null) {
            filterBinds.put(BIND_STATUS, resolvedStatus);
        }

        // The clause list is derived from the bind map, so a fragment can never be added without its
        // bind and a bind can never be left unused - Database.queryWithBinds rejects both.
        String whereClause = whereClauseFor(filterBinds);

        try {
            Integer totalCount = Database.countQueryWithBinds(
                'SELECT COUNT() FROM Refund__c' + whereClause,
                filterBinds,
                AccessLevel.USER_MODE
            );

            Integer resolvedPage = clampPageNumber(requestedPage, totalCount, resolvedPageSize);
            Integer rowOffset = (resolvedPage - FIRST_PAGE_NUMBER) * resolvedPageSize;

            Map<String, Object> pageBinds = new Map<String, Object>(filterBinds);
            pageBinds.put(BIND_ROW_LIMIT, resolvedPageSize);
            pageBinds.put(BIND_ROW_OFFSET, rowOffset);

            List<Refund__c> refunds = (List<Refund__c>) Database.queryWithBinds(
                'SELECT ' +
                    ROW_FIELDS +
                    ' FROM Refund__c' +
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
            // List<RefundRow> cannot be handed to the PayForcePage constructor.
            List<Object> rows = new List<Object>();
            for (Refund__c refund : refunds) {
                rows.add(new RefundRow(refund));
            }
            return new PayForcePage(rows, totalCount, resolvedPage, resolvedPageSize);
        } catch (Exception e) {
            // UNIVERSAL RULE 5: a raw QueryException never reaches the browser.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController.getRefunds failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(LIST_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // shared validation
    // ================================================================================

    /** What submitRefund and refundPayment both need after validating: the payment and the amount. */
    private class Eligible {
        Payment__c payment;
        Decimal amount;
        /** The refundable balance before this request, kept only so a caller can put it in an audit line. */
        Decimal remainingBefore;
    }

    /**
     * The four refusals submitRefund and refundPayment both enforce, checked in the order the
     * contract lists them: no payment selected; the payment is not Captured; the amount is null or
     * does not round to more than zero at the deployed currency scale; the amount exceeds
     * Amount__c - Total_Refunded__c. Nothing here is specific to either caller's own next step -
     * neither the reason code nor the gateway is touched.
     *
     * @param amount rounded to two decimal places (HALF_UP) before it is checked, so the value
     *               validated is the value stored. A stray third decimal cannot slip past the
     *               balance check and then round up into an over-refund on insert.
     */
    private static Eligible requireEligiblePayment(Id paymentId, Decimal amount) {
        if (paymentId == null) {
            throw auraError(PAYMENT_ID_REQUIRED_MESSAGE);
        }
        Payment__c payment = loadPayment(paymentId);

        if (payment.Status__c != PAYMENT_CAPTURED && payment.Status__c != PAYMENT_PARTIALLY_REFUNDED) {
            throw auraError(String.format(NOT_CAPTURED_TEMPLATE, new List<String>{ String.valueOf(payment.Status__c) }));
        }

        if (amount == null) {
            throw auraError(AMOUNT_REQUIRED_MESSAGE);
        }
        Decimal requested = amount.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        if (requested <= 0) {
            throw auraError(AMOUNT_REQUIRED_MESSAGE);
        }

        Decimal remaining = remainingBalance(payment);
        if (requested > remaining) {
            throw auraError(
                String.format(EXCEEDS_BALANCE_TEMPLATE, new List<String>{ formatMoney(remaining, payment.Currency__c) })
            );
        }

        /*
         * Braintree can return only the whole payment before it settles (by cancelling it), so a Braintree
         * refund is always the full remaining balance. The refund form locks the amount to match; this is
         * the same rule for any caller that does not go through that form.
         */
        if (isBraintree(payment) && requested != remaining) {
            throw auraError(
                String.format(BRAINTREE_FULL_ONLY_TEMPLATE, new List<String>{ formatMoney(remaining, payment.Currency__c) })
            );
        }

        Eligible out = new Eligible();
        out.payment = payment;
        out.amount = requested;
        out.remainingBefore = remaining;
        return out;
    }

    // ================================================================================
    // submitRefund
    // ================================================================================

    /**
     * Raises a refund against a captured payment.
     *
     * Refusals, checked in the order the contract lists them:
     *   1. no payment selected;
     *   2. the payment is not Captured - money that never settled cannot be returned, and a payment
     *      that is already fully Refunded is not Captured either, so that case falls out here;
     *   3. the amount is null, or does not round to more than zero at the deployed currency scale;
     *   4. the amount exceeds Amount__c - Total_Refunded__c, reported with the exact contract wording.
     *
     * The status check runs before the amount checks deliberately: an operator looking at a Failed
     * payment needs to be told the payment is wrong, not that they typed the wrong number into a box
     * they should not be using at all.
     *
     * Not cacheable - it writes (UNIVERSAL RULE 4).
     *
     * @param amount     rounded to two decimal places (HALF_UP) before it is checked, so the value
     *                   validated is the value stored. A stray third decimal cannot slip past the
     *                   balance check and then round up into an over-refund on insert.
     * @param reasonCode one deployed Refund__c.Reason_Code__c value, or blank. The field is optional
     *                   but restricted, so blank is stored as null and anything undeployed is
     *                   rejected by name here rather than as INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST.
     *
     * @return the refund as it now stands, so the caller can prepend one row instead of re-querying
     *         the whole table.
     */
    @AuraEnabled
    public static RefundRow submitRefund(Id paymentId, Decimal amount, String reasonCode) {
        Eligible validated = requireEligiblePayment(paymentId, amount);
        Payment__c payment = validated.payment;
        Decimal requested = validated.amount;
        String resolvedReasonCode = canonicalReasonCode(reasonCode);

        Refund__c refund = new Refund__c(
            Payment__c = payment.Id,
            Refund_Amount__c = requested,
            Reason_Code__c = resolvedReasonCode,
            Status__c = REFUND_SUBMITTED,
            Requester__c = currentPlatformUserId()
        );

        try {
            Database.insert(refund, AccessLevel.USER_MODE);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController.submitRefund could not insert a refund against payment ' +
                    payment.Id +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(SUBMIT_FAILED_MESSAGE);
        }

        // Re-queried rather than assembled in memory: Name is an AutoNumber and
        // Approval_Threshold_Exceeded__c is a formula, so neither exists on the record just inserted.
        Refund__c saved = loadRefund(refund.Id);

        PayForceAuditLogger.log(
            AUDIT_EVENT_CREATE,
            saved.Id,
            REFUND_OBJECT_API_NAME,
            'Refund ' +
                saved.Name +
                ' raised for ' +
                formatMoney(requested, payment.Currency__c) +
                ' against payment ' +
                payment.Name +
                ' (' +
                formatMoney(payment.Amount__c, payment.Currency__c) +
                ', ' +
                formatMoney(validated.remainingBefore, payment.Currency__c) +
                ' refundable before this request). Reason code: ' +
                (String.isBlank(resolvedReasonCode) ? 'not given' : resolvedReasonCode) +
                '. Status: ' +
                REFUND_SUBMITTED +
                '.'
        );

        return new RefundRow(saved);
    }

    // ================================================================================
    // refundPayment
    // ================================================================================

    /**
     * The one-click Refund button on a payment's own record: validates, calls the gateway, and
     * writes the outcome as a single already-Processed (or Refund Failed) row, in one request.
     *
     * By product decision this never consults Approval_Threshold_Exceeded__c and never leaves a
     * refund sitting in Submitted or Approved - every refund raised through this method is decided
     * the moment it is asked for, for any amount. That is a deliberate difference from
     * submitRefund/approveRefund/processRefund, not an oversight: see refundPayment VS THE
     * FOUR-STEP FLOW in the class header for why both entry points exist side by side.
     *
     * The same four refusals as submitRefund guard the amount before anything is written or called:
     * no payment selected, payment not Captured, amount missing or non-positive, amount over the
     * remaining balance. Only after those pass does this reach the gateway.
     *
     * Not cacheable - it writes and calls out.
     *
     * @return the refund as it now stands - Processed with the gateway's own id, or Refund Failed
     *         with the reason in the audit trail. Never throws for a gateway decline; only for a
     *         request that could not legally be attempted at all.
     */
    @AuraEnabled
    public static RefundRow refundPayment(Id paymentId, Decimal refundAmount, String reasonCode) {
        Eligible validated = requireEligiblePayment(paymentId, refundAmount);
        Payment__c payment = validated.payment;
        String resolvedReasonCode = canonicalReasonCode(reasonCode);

        // Cash never touched a gateway, so there is nothing for one to refund against - the money
        // is handed back the same way it was taken in, and the refund is booked directly rather
        // than sent to callGateway, where a blank Gateway_Transaction_Token__c would only fail it.
        Boolean isCash = (payment.Payment_Method_Type__c == METHOD_TYPE_CASH);
        PayForceGatewayService.AuthResult result;
        if (isCash) {
            result = new PayForceGatewayService.AuthResult();
            result.success = true;
            result.transactionToken = null;
        } else {
            result = callGateway(payment, validated.amount);
        }

        // Requester and Approver are the same person here: the one-click button IS the approval,
        // performed by whoever pressed it, whether or not the gateway went on to accept the refund.
        Id actingUserId = currentPlatformUserId();
        Refund__c refund = new Refund__c(
            Payment__c = payment.Id,
            Refund_Amount__c = validated.amount,
            Reason_Code__c = resolvedReasonCode,
            Requester__c = actingUserId,
            Approver__c = actingUserId
        );
        if (result.success == true) {
            refund.Status__c = REFUND_PROCESSED;
            refund.Processed_Date__c = System.now();
            refund.Gateway_Refund_Id__c = truncate(result.transactionToken, GATEWAY_REFUND_ID_MAX_LENGTH);
        } else {
            refund.Status__c = REFUND_FAILED;
        }

        try {
            Database.insert(refund, AccessLevel.USER_MODE);
        } catch (Exception e) {
            // The gateway has already been asked, and may have already returned the money. Losing
            // the record now would be losing the only trace that happened, so this is reported as a
            // save failure rather than silently retried into a possible second refund.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController.refundPayment could not save the outcome for payment ' +
                    payment.Id + ' (gateway success=' + result.success + ') - ' +
                    e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(SUBMIT_FAILED_MESSAGE);
        }

        if (result.success != true) {
            PayForceAuditLogger.log(
                AUDIT_EVENT_PAYMENT_PROCESSED,
                refund.Id,
                REFUND_OBJECT_API_NAME,
                'Refund ' + refund.Name + ' for ' + formatMoney(validated.amount, payment.Currency__c) +
                    ' against payment ' + payment.Name + ' was not processed. ' +
                    String.format(GATEWAY_REFUND_FAILED_TEMPLATE, new List<String>{ String.isBlank(result.errorMessage) ?
                        'the gateway gave no reason.' : result.errorMessage }) +
                    ' The payment balance is unchanged and this can be retried. Reason code: ' +
                    (String.isBlank(resolvedReasonCode) ? 'not given' : resolvedReasonCode) + '.'
            );
            RefundRow failedRow = new RefundRow(loadRefund(refund.Id));
            failedRow.failureReason = String.isBlank(result.errorMessage) ? 'The gateway gave no reason.' : result.errorMessage;
            return failedRow;
        }

        // The roll-up the platform recalculated when the insert above committed. Read back from the
        // database, never derived from the stale in-memory payment - see WHY THE PARENT IS
        // RE-QUERIED in the class header.
        Payment__c reloaded = loadPayment(payment.Id);
        Decimal paymentAmount = (reloaded.Amount__c == null)
            ? 0
            : reloaded.Amount__c.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        Decimal totalRefunded = (reloaded.Total_Refunded__c == null)
            ? 0
            : reloaded.Total_Refunded__c.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        String paymentStatus = (totalRefunded >= paymentAmount) ? PAYMENT_REFUNDED : PAYMENT_PARTIALLY_REFUNDED;

        if (reloaded.Status__c != paymentStatus) {
            try {
                Database.update(new Payment__c(Id = payment.Id, Status__c = paymentStatus), AccessLevel.USER_MODE);
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'PayForceRefundController.refundPayment processed refund ' + refund.Id +
                        ' but could not move payment ' + payment.Id + ' to ' + paymentStatus + ' - ' +
                        e.getTypeName() + ': ' + e.getMessage()
                );
                throw auraError(PAYMENT_NOT_UPDATED_MESSAGE);
            }
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            refund.Id,
            REFUND_OBJECT_API_NAME,
            'Refund ' + refund.Name + ' for ' + formatMoney(validated.amount, payment.Currency__c) +
                ' was submitted and processed in one action against payment ' + payment.Name +
                '. Total refunded is now ' + formatMoney(totalRefunded, payment.Currency__c) + ' of ' +
                formatMoney(paymentAmount, payment.Currency__c) + ', so the payment is ' + paymentStatus +
                '. ' + (isCash
                    ? 'This was a cash payment, so no gateway was called - the refund was recorded directly.'
                    : 'Gateway refund id ' + refund.Gateway_Refund_Id__c + '.') +
                ' Reason code: ' +
                (String.isBlank(resolvedReasonCode) ? 'not given' : resolvedReasonCode) +
                '. Raised through the one-click Refund action, so no separate approval step applied.'
        );

        Refund__c saved = loadRefund(refund.Id);
        if (saved.Payment__r != null) {
            saved.Payment__r.Status__c = paymentStatus;
        }
        return new RefundRow(saved);
    }

    // ================================================================================
    // approveRefund / denyRefund
    // ================================================================================

    /**
     * Approves a refund that is waiting for a decision. Submitted is the only status accepted, so an
     * already Approved, Denied or Processed refund is refused rather than silently re-approved.
     *
     * Audited with event type Refund Approval, as the contract requires. Not cacheable - it writes.
     */
    @AuraEnabled
    public static RefundRow approveRefund(Id refundId) {
        return decide(refundId, REFUND_APPROVED, 'approved', null);
    }

    /**
     * Denies a refund that is waiting for a decision. Submitted is the only status accepted.
     *
     * The reason is recorded in the audit trail, not on the record - Refund__c has no field for it,
     * and Reason_Code__c holds the reason the refund was asked for. A blank reason is accepted; see
     * the header for why no fifth refusal was invented here.
     *
     * Audited with event type Refund Approval - the contract puts both halves of the decision under
     * that one event type, and a denial is as much a refund approval decision as an approval is.
     * Not cacheable - it writes.
     */
    @AuraEnabled
    public static RefundRow denyRefund(Id refundId, String reason) {
        return decide(refundId, REFUND_DENIED, 'denied', reason);
    }

    /**
     * The one implementation behind approveRefund and denyRefund. Both refuse anything that is not
     * Submitted, both write exactly one field, and both audit under the same event type, so writing
     * them twice would only create two places for the guard to rot.
     */
    private static RefundRow decide(Id refundId, String newStatus, String verb, String reason) {
        if (refundId == null) {
            throw auraError(REFUND_ID_REQUIRED_MESSAGE);
        }

        Refund__c refund = loadRefund(refundId);

        if (refund.Status__c != REFUND_SUBMITTED) {
            throw auraError(
                String.format(NOT_SUBMITTED_TEMPLATE, new List<String>{ verb, String.valueOf(refund.Status__c) })
            );
        }

        Id approverId = currentPlatformUserId();
        try {
            // A fresh, narrow record rather than the queried one: user-mode DML checks field-level
            // security on everything it is handed, and there is no reason to ask for edit access to
            // the whole row just to record a decision.
            Database.update(
                new Refund__c(Id = refund.Id, Status__c = newStatus, Approver__c = approverId),
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController could not record the ' +
                    verb +
                    ' decision on refund ' +
                    refund.Id +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(DECISION_FAILED_MESSAGE);
        }

        // Keep the in-memory copy in step so the row handed back reflects what was just written,
        // without spending a second query on it.
        refund.Status__c = newStatus;
        refund.Approver__c = approverId;

        PayForceAuditLogger.log(
            AUDIT_EVENT_REFUND_APPROVAL,
            refund.Id,
            REFUND_OBJECT_API_NAME,
            'Refund ' +
                refund.Name +
                ' for ' +
                formatMoney(refund.Refund_Amount__c, currencyOf(refund)) +
                ' against payment ' +
                paymentNameOf(refund) +
                ' was ' +
                verb +
                '. Reason: ' +
                (String.isBlank(reason) ? NO_REASON_GIVEN : truncate(reason.trim(), AUDIT_REASON_MAX_LENGTH))
        );

        return new RefundRow(refund);
    }

    // ================================================================================
    // processRefund
    // ================================================================================

    /**
     * Sends an approved refund to the gateway and, once it accepts it, brings the parent payment
     * into line.
     *
     * Order of work, and it matters:
     *   1. load the refund with its parent;
     *   2. refuse anything that is not Approved - this is what stops a refund being processed twice;
     *   3. call the gateway BEFORE any DML - Apex refuses a callout once uncommitted work is
     *      pending in the same transaction, so the call has to happen first or not at all here;
     *   4. on a gateway failure, stamp Refund Failed and stop - the payment is untouched, so the
     *      same balance is available to try again;
     *   5. on success, stamp Processed, Processed_Date__c and the gateway's own refund id;
     *   6. re-read the parent so Total_Refunded__c carries the roll-up the platform just recalculated;
     *   7. move the parent to Refunded when the whole amount is back, otherwise Partially Refunded;
     *   8. audit, either way.
     *
     * Step 6 is not an optimisation that can be skipped - see WHY THE PARENT IS RE-QUERIED in the
     * class header. Step 7 is skipped when the parent is already in the status it would be set to,
     * so re-processing a landscape of already-refunded payments does not burn DML on no-op updates.
     *
     * A DECLINED REFUND IS NOT AN EXCEPTION. Same convention PayForceCheckoutController uses for a
     * declined authorisation: the row is returned in its Refund Failed state rather than thrown, so
     * the caller renders it like any other status instead of catching a special case.
     *
     * Not cacheable - it writes.
     */
    @AuraEnabled
    public static RefundRow processRefund(Id refundId) {
        if (refundId == null) {
            throw auraError(REFUND_ID_REQUIRED_MESSAGE);
        }

        Refund__c refund = loadRefund(refundId);

        if (refund.Status__c != REFUND_APPROVED) {
            throw auraError(String.format(NOT_APPROVED_TEMPLATE, new List<String>{ String.valueOf(refund.Status__c) }));
        }

        PayForceGatewayService.AuthResult result = callGateway(refund.Payment__r, refund.Refund_Amount__c);
        if (result.success != true) {
            return recordFailedRefund(refund, result);
        }
        return recordProcessedRefund(refund, result);
    }

    /**
     * The one call to the gateway, shared by processRefund and refundPayment so the two entry
     * points can never drift into asking Stripe two different ways for the same thing.
     *
     * Never throws GatewayException past this point: a merchant with no active connection, or one
     * on a gateway with no refund support, is exactly as much "the refund did not go through" as a
     * card-side decline, and both are reported through the same AuthResult shape rather than one
     * being an exception and the other a row.
     */
    private static PayForceGatewayService.AuthResult callGateway(Payment__c payment, Decimal amount) {
        if (payment == null || String.isBlank(payment.Gateway_Transaction_Token__c)) {
            PayForceGatewayService.AuthResult failed = new PayForceGatewayService.AuthResult();
            failed.success = false;
            failed.errorMessage = NO_TRANSACTION_TOKEN_MESSAGE;
            return failed;
        }
        try {
            // What is already refunded goes into the gateway's request key, so a second refund of the same
            // amount is a new request rather than a replay of the first - see PayForcePayPalAdapter.refundCapture.
            // The gateway that took the payment, not whichever is active today: after a gateway switch the
            // old payments belong to the old gateway, and its transaction id means nothing to the new one.
            return PayForceGatewayService.refund(
                payment.Merchant__c, payment.Gateway_Connection__c, payment.Gateway_Transaction_Token__c,
                amount, payment.Currency__c,
                String.valueOf(payment.Total_Refunded__c == null ? 0 : payment.Total_Refunded__c)
            );
        } catch (PayForceGatewayService.GatewayException e) {
            PayForceGatewayService.AuthResult failed = new PayForceGatewayService.AuthResult();
            failed.success = false;
            failed.errorMessage = e.getMessage();
            return failed;
        }
    }

    /** The gateway declined, or could not be reached. The payment is left exactly as it was. */
    private static RefundRow recordFailedRefund(Refund__c refund, PayForceGatewayService.AuthResult result) {
        try {
            Database.update(new Refund__c(Id = refund.Id, Status__c = REFUND_FAILED), AccessLevel.USER_MODE);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController could not record the failure of refund ' +
                    refund.Id + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(PROCESS_FAILED_MESSAGE);
        }
        refund.Status__c = REFUND_FAILED;

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            refund.Id,
            REFUND_OBJECT_API_NAME,
            'Refund ' + refund.Name + ' for ' +
                formatMoney(refund.Refund_Amount__c, currencyOf(refund)) +
                ' was not processed. ' +
                String.format(GATEWAY_REFUND_FAILED_TEMPLATE, new List<String>{ String.isBlank(result.errorMessage) ?
                    'the gateway gave no reason.' : result.errorMessage }) +
                ' The payment balance is unchanged and this can be retried.'
        );
        RefundRow failedRow = new RefundRow(refund);
        failedRow.failureReason = String.isBlank(result.errorMessage) ? 'The gateway gave no reason.' : result.errorMessage;
        return failedRow;
    }

    /** The gateway accepted the refund. Same bookkeeping the LOCAL- path always did, real id now. */
    private static RefundRow recordProcessedRefund(Refund__c refund, PayForceGatewayService.AuthResult result) {
        DateTime processedAt = System.now();
        String gatewayRefundId = truncate(result.transactionToken, GATEWAY_REFUND_ID_MAX_LENGTH);

        try {
            Database.update(
                new Refund__c(
                    Id = refund.Id,
                    Status__c = REFUND_PROCESSED,
                    Processed_Date__c = processedAt,
                    Gateway_Refund_Id__c = gatewayRefundId
                ),
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController.processRefund could not record refund ' +
                    refund.Id +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(PROCESS_FAILED_MESSAGE);
        }

        refund.Status__c = REFUND_PROCESSED;
        refund.Processed_Date__c = processedAt;
        refund.Gateway_Refund_Id__c = gatewayRefundId;

        // The roll-up the platform recalculated when the child update above committed. Read back from
        // the database, never derived from the stale in-memory parent.
        Payment__c parent = loadPayment(refund.Payment__c);
        // Both sides are compared at the deployed currency scale, and both are rounded the same way,
        // so a payment whose refunds add up to the last cent is Refunded rather than left one
        // hundredth short and reported as Partially Refunded for ever.
        Decimal paymentAmount = (parent.Amount__c == null)
            ? 0
            : parent.Amount__c.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        Decimal totalRefunded = (parent.Total_Refunded__c == null)
            ? 0
            : parent.Total_Refunded__c.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        String paymentStatus = (totalRefunded >= paymentAmount) ? PAYMENT_REFUNDED : PAYMENT_PARTIALLY_REFUNDED;

        if (parent.Status__c != paymentStatus) {
            try {
                Database.update(new Payment__c(Id = parent.Id, Status__c = paymentStatus), AccessLevel.USER_MODE);
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'PayForceRefundController.processRefund recorded refund ' +
                        refund.Id +
                        ' but could not move payment ' +
                        parent.Id +
                        ' to ' +
                        paymentStatus +
                        ' - ' +
                        e.getTypeName() +
                        ': ' +
                        e.getMessage()
                );
                throw auraError(PAYMENT_NOT_UPDATED_MESSAGE);
            }
        }

        // Refresh the parent held on the row wrapper so the caller sees the status that was written.
        // Only Status__c is touched: Total_Refunded__c is a roll-up summary and Net_Amount__c is a
        // formula, and Apex refuses at compile time to assign to either.
        if (refund.Payment__r != null) {
            refund.Payment__r.Status__c = paymentStatus;
        }

        PayForceAuditLogger.log(
            AUDIT_EVENT_PAYMENT_PROCESSED,
            refund.Id,
            REFUND_OBJECT_API_NAME,
            'Refund ' +
                refund.Name +
                ' for ' +
                formatMoney(refund.Refund_Amount__c, parent.Currency__c) +
                ' was processed against payment ' +
                parent.Name +
                '. Total refunded is now ' +
                formatMoney(totalRefunded, parent.Currency__c) +
                ' of ' +
                formatMoney(paymentAmount, parent.Currency__c) +
                ', so the payment is ' +
                paymentStatus +
                '. Gateway refund id ' +
                gatewayRefundId +
                '.'
        );

        return new RefundRow(refund);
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
        return clauses.isEmpty() ? '' : ' WHERE ' + String.join(clauses, ' AND ');
    }

    /**
     * Turns a typed search term into a bound LIKE pattern.
     *
     *   1. Trim, so a stray space does not fail every match.
     *   2. String.escapeSingleQuotes, the second line of defence the contract asks for. Inert behind
     *      a bind variable - the value is data and is never parsed as SOQL - and kept so the guard
     *      survives any future refactor that reaches for concatenation.
     *   3. Escape the SOQL LIKE metacharacters, backslash first. A user who types "%" should not
     *      match every refund in the org, and because this runs after step 2 the backslash that
     *      escapeSingleQuotes just inserted is doubled into a well-defined literal, so the pattern
     *      handed to LIKE only ever contains the three escape pairs the platform documents.
     *   4. Wrap in % ... % for a contains match. SOQL LIKE is already case-insensitive on text
     *      fields, so no UPPER() is needed - and wrapping the field in a function would kill the index.
     */
    private static String likePattern(String searchTerm) {
        String cleaned = String.escapeSingleQuotes(searchTerm.trim());
        cleaned = cleaned.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_');
        return '%' + cleaned + '%';
    }

    /**
     * Resolves a filter argument to the exact value deployed on a restricted picklist.
     *
     * Blank means "no filter" and returns null. Anything else is matched case-insensitively and
     * returned in its deployed casing, so "submitted" filters on Submitted. A value that is not
     * deployed is rejected here, naming what is legal, rather than being bound into the query and
     * coming back as a silently empty table.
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
        throw auraError(
            String.format(
                UNKNOWN_FILTER_TEMPLATE,
                new List<String>{ trimmed, filterLabel, sortedList(deployedValues) }
            )
        );
    }

    /** Same resolution for Reason_Code__c, whose message names no filter and so takes its own template. */
    private static String canonicalReasonCode(String supplied) {
        if (String.isBlank(supplied)) {
            return null;
        }
        String trimmed = supplied.trim();
        for (String deployed : REFUND_REASON_CODES) {
            if (deployed.equalsIgnoreCase(trimmed)) {
                return deployed;
            }
        }
        throw auraError(
            String.format(UNKNOWN_REASON_CODE_TEMPLATE, new List<String>{ trimmed, sortedList(REFUND_REASON_CODES) })
        );
    }

    private static String sortedList(Set<String> values) {
        List<String> allowed = new List<String>(values);
        allowed.sort();
        return String.join(allowed, ', ');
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
     * Two ceilings apply: the result set has a last populated page, and SOQL will not accept an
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

    /** Loads the one payment a refund is about, with everything the guards and the audit line need. */
    private static Payment__c loadPayment(Id paymentId) {
        List<Payment__c> found = null;
        try {
            found = (List<Payment__c>) Database.queryWithBinds(
                'SELECT ' + PAYMENT_FIELDS + ' FROM Payment__c WHERE Id = :' + BIND_PAYMENT_ID + ' LIMIT 1',
                new Map<String, Object>{ BIND_PAYMENT_ID => paymentId },
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController could not load payment ' + paymentId + ' - ' + e.getTypeName() + ': ' + e.getMessage()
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

    /** Loads one refund with the full row field list, so any caller can build a RefundRow from it. */
    private static Refund__c loadRefund(Id refundId) {
        List<Refund__c> found = null;
        try {
            found = (List<Refund__c>) Database.queryWithBinds(
                'SELECT ' + ROW_FIELDS + ' FROM Refund__c WHERE Id = :' + BIND_REFUND_ID + ' LIMIT 1',
                new Map<String, Object>{ BIND_REFUND_ID => refundId },
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRefundController could not load refund ' + refundId + ' - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(REFUND_LOAD_FAILED_MESSAGE);
        }

        if (found.isEmpty()) {
            throw auraError(REFUND_NOT_FOUND_MESSAGE);
        }
        return found[0];
    }

    /**
     * The Platform_User__c that mirrors the running Salesforce user, or null when there is none.
     *
     * Requester__c and Approver__c point at Platform_User__c, not at User, so UserInfo.getUserId()
     * cannot be written into either. One LIMIT 1 query resolves the mirror through
     * Platform_User__c.User__c. Every failure - no mirror row, no read access to the object - returns
     * null rather than throwing: attribution is a convenience, and refusing to record a refund
     * because a mirror row is missing would be a far worse outcome than an empty lookup. The
     * authoritative actor is Audit_Log__c.Actor_User__c, which PayForceAuditLogger always stamps.
     */
    private static Id currentPlatformUserId() {
        try {
            List<Platform_User__c> mirrors = [
                SELECT Id
                FROM Platform_User__c
                WHERE User__c = :UserInfo.getUserId()
                WITH USER_MODE
                ORDER BY CreatedDate ASC
                LIMIT 1
            ];
            return mirrors.isEmpty() ? null : mirrors[0].Id;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.WARN,
                'PayForceRefundController could not resolve a Platform_User__c for the running user - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            return null;
        }
    }

    // ================================================================================
    // VALUE HELPERS
    // ================================================================================

    /**
     * What is still refundable on a payment: Amount__c minus the roll-up of everything already
     * processed, floored at zero and rounded to the deployed currency scale.
     *
     * Total_Refunded__c is normalised rather than trusted. A payment with no Processed children can
     * come back as null or as zero depending on how the platform materialises an empty roll-up, and
     * `null - something` in Apex is an immediate NullPointerException, so the whole refusal would
     * turn into a system error on exactly the payments that have never been refunded. The floor at
     * zero covers the other direction: a payment whose amount was edited downwards after a refund was
     * processed would otherwise report a negative balance, and refusing with a negative number in the
     * message reads as a bug rather than as a rule.
     */
    private static Decimal remainingBalance(Payment__c payment) {
        Decimal amount = (payment.Amount__c == null) ? 0 : payment.Amount__c;
        Decimal refunded = (payment.Total_Refunded__c == null) ? 0 : payment.Total_Refunded__c;
        Decimal remaining = amount - refunded;
        if (remaining < 0) {
            remaining = 0;
        }
        return remaining.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
    }

    /**
     * Money as it appears in a message: the currency code and the amount at two decimal places.
     *
     * String.valueOf on a scaled Decimal rather than Decimal.format(): format() applies the running
     * user's locale grouping, so the same refusal would read "1,250.00" for one operator and
     * "1.250,00" for another, and no test could pin the message the contract fixes.
     */
    private static String formatMoney(Decimal amount, String currencyCode) {
        Decimal scaled = (amount == null) ? 0 : amount.setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
        String rendered = String.valueOf(scaled);
        return String.isBlank(currencyCode) ? rendered : currencyCode.trim() + ' ' + rendered;
    }

    /** The parent payment's currency, for a message, without assuming the parent was queried. */
    private static String currencyOf(Refund__c refund) {
        return (refund.Payment__r == null) ? null : refund.Payment__r.Currency__c;
    }

    /** The parent payment's number, for a message, without assuming the parent was queried. */
    private static String paymentNameOf(Refund__c refund) {
        return (refund.Payment__r == null) ? String.valueOf(refund.Payment__c) : refund.Payment__r.Name;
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
     * test, which would make every message assertion in PayForceRefundControllerTest vacuous.
     */
    private static AuraHandledException auraError(String message) {
        AuraHandledException error = new AuraHandledException(message);
        error.setMessage(message);
        return error;
    }
}