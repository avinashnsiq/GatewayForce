/**
 * PayForceSettlementController
 * ----------------------------
 * Backend for the GatewayForce Settlements view: a filtered, paged table of Settlement_Batch__c rows,
 * the expected-versus-deposited chart above it, and the row-level Reconcile action.
 *
 * PUBLIC SURFACE
 *   getSettlements(status, pageNumber, pageSize) -> PayForcePage of SettlementRow
 *   getSettlementTrend(days)                     -> List<SettlementTrendPoint>
 *   reconcileBatch(batchId)                      -> SettlementRow
 *
 *   The reconciliation rule itself lives in PayForceSettlementService and is not duplicated here.
 *   This class is the view: it filters, pages, shapes and audits; the service decides verdicts.
 *
 * THE MISSING FIELD - where transactionCount comes from
 *   Settlement_Batch__c carries no transaction-count field. Every field on the deployed object was
 *   read: Batch_Date__c, Deposited_Amount__c, Expected_Amount__c, Gateway__c, Merchant__c,
 *   Reconciliation_Status__c and the Variance__c formula. There is nothing to count with, and
 *   Payment__c carries no lookup back to a batch either, so the two are joined the only way the
 *   metadata allows: by merchant and by day.
 *
 *   transactionCount is therefore DERIVED - the number of Captured Payment__c rows for that batch's
 *   merchant whose Processed_Date__c falls on that batch's Batch_Date__c. That is the same
 *   population PayForceSettlementService.buildBatchForDate sums into Expected_Amount__c, so the
 *   count and the amount on a row always describe the same set of payments.
 *
 *   One aggregate query serves a whole page, grouped by merchant and day and bounded by the
 *   merchants and the date span actually on that page. It is the one query in this class allowed to
 *   fail quietly: a page of batches with every count showing 0 is a usable settlements table, while
 *   a whole view that will not load because a derived nicety hit the 2,000-group aggregate ceiling
 *   is not. The failure is written to the debug log, and the wrapper documents the 0.
 *
 * QUERY BUDGET  (UNIVERSAL RULE 1 - nothing queries or writes inside a loop)
 *   getSettlements     3 SOQL: one COUNT, one page of rows, one aggregate for the derived counts.
 *                      The count query is skipped when the page came back empty.
 *   getSettlementTrend 1 SOQL. The zero-fill is done in memory, never by querying per day.
 *   reconcileBatch     1 SOQL and at most 1 DML inside the service, then 1 row query, 1 aggregate
 *                      and 1 audit insert here.
 *
 * PAGING
 *   pageNumber is 1-based, pageSize is clamped to 1..200 and defaults to 25 - the same contract
 *   every other GatewayForce list controller follows - and the requested page is clamped down to the
 *   last page that holds rows and to the SOQL OFFSET ceiling of 2000, so a client asking for page
 *   500 gets the last page instead of a QueryException.
 *
 * SOQL SAFETY
 *   The only dynamic part of any query here is which literal WHERE fragment is present. The status
 *   filter is resolved against the deployed Reconciliation_Status__c value set before it goes
 *   anywhere near a query and is rejected by name if it is not deployed, so only one of three known
 *   constants is ever bound - and it is bound, through Database.queryWithBinds, never concatenated.
 *   No free-text search reaches this class at all.
 *
 * NAMESPACE  (the trap that has already broken this build once)
 *   The org carries the GatewayForce prefix, so getPopulatedFieldsAsMap(), Schema.getGlobalDescribe()
 *   and sObject.get('Field__c') come back keyed GatewayForce__Field__c and a bare name silently
 *   misses. None of the three appears here. Row fields are read by direct, compile-checked access
 *   (batch.Merchant__r.Name), and every aggregate column carries an explicit SOQL alias that is read
 *   back by that alias (row.get('merchantKey')) - an alias is chosen by the query author and is
 *   never namespaced. The field list used to build the dynamic query is written unprefixed because
 *   the query compiler resolves the namespace in a dynamic query exactly as it does in a static one.
 *
 * ERROR POSTURE  (UNIVERSAL RULE 5)
 *   Argument validation throws first, with a specific message the user can act on. Everything else
 *   is wrapped and rethrown as an AuraHandledException carrying a fixed, user-safe sentence, with
 *   the real exception left in the debug log - no SOQL text, no field name, no stack trace reaches
 *   the browser. The message is set through the constructor and through setMessage, because
 *   AuraHandledException.getMessage() otherwise reports "Script-thrown exception" and both the user
 *   and the test assertion learn nothing.
 *
 * SECURITY
 *   The row queries and the row-level read after a reconcile run through AccessLevel.USER_MODE, so
 *   field-level security is enforced on top of sharing. The two aggregate queries are the documented
 *   exception: they return no field value to the client - only a COUNT, a SUM and the grouping key
 *   that scopes it - and `with sharing` still decides which rows they see.
 *
 *   No card number, CVV, expiry, gateway secret or gateway transaction token is read or returned
 *   anywhere in this class. A settlement row is money in aggregate; instrument identifiers have no
 *   business on it.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Every caller is an authenticated internal user looking at
 *   their own merchants' payouts; there is no guest path into this class.
 *
 * FIELD PROVENANCE
 *   Every API name and picklist value below was read out of objects/Settlement_Batch__c/fields/ and
 *   objects/Payment__c/fields/. Nothing is guessed. Variance__c is a formula and Name is an
 *   SB-{00000} AutoNumber; neither is ever written.
 */
public with sharing class PayForceSettlementController {
    // ================================================================================
    // WRAPPERS
    // Every member is `@AuraEnabled public` per UNIVERSAL RULE 6, including the members
    // PayForcePage erases to Object when it carries them.
    // ================================================================================

    /** One line of the settlements table. */
    public class SettlementRow {
        @AuraEnabled
        public Id id;

        /** The SB- AutoNumber. */
        @AuraEnabled
        public String name;

        @AuraEnabled
        public String merchantName;

        /** Settlement_Batch__c.Batch_Date__c. Serialises to the LWC as an ISO "yyyy-mm-dd" string. */
        @AuraEnabled
        public Date batchDate;

        /** Settlement_Batch__c.Gateway__c - the brand, e.g. Stripe. Null when none was recorded. */
        @AuraEnabled
        public String gateway;

        /** What GatewayForce expected the gateway to pay out. Never null: 0.00 when unset. */
        @AuraEnabled
        public Decimal expectedAmount;

        /** What the gateway actually deposited. Never null: 0.00 when the deposit has not posted. */
        @AuraEnabled
        public Decimal depositedAmount;

        /** The deployed Variance__c formula, deposited less expected. Negative means short-paid. */
        @AuraEnabled
        public Decimal variance;

        /** Reconciliation_Status__c: Pending, Reconciled or Mismatch. */
        @AuraEnabled
        public String status;

        /**
         * Captured payments for this merchant on this batch date - derived, because the object has
         * no such field. 0 both when there genuinely were none and, per the header, when the derived
         * count could not be computed.
         */
        @AuraEnabled
        public Integer transactionCount;

        /**
         * Builds a row from a Settlement_Batch__c queried with ROW_FIELDS. Every read is direct field
         * access, so the GatewayForce prefix is resolved by the compiler; a record queried with a
         * narrower field list would throw SObjectException here, which is why the reconcile path
         * re-queries with the same field list rather than writing its own.
         */
        public SettlementRow(Settlement_Batch__c batch, Integer transactionCount) {
            this.id = batch.Id;
            this.name = batch.Name;
            this.merchantName = (batch.Merchant__r == null) ? null : batch.Merchant__r.Name;
            this.batchDate = batch.Batch_Date__c;
            this.gateway = batch.Gateway__c;
            this.expectedAmount = money(batch.Expected_Amount__c);
            this.depositedAmount = money(batch.Deposited_Amount__c);
            this.variance = money(batch.Variance__c);
            this.status = batch.Reconciliation_Status__c;
            this.transactionCount = (transactionCount == null) ? 0 : transactionCount;
        }
    }

    /**
     * One day of the settlement chart. Present for every day in the window, including days with no
     * batches at all - a chart that silently omits a quiet day draws a straight line across it and
     * lies about the shape of the week.
     */
    public class SettlementTrendPoint {
        /** Short axis label, e.g. "24 Aug". Built in GMT so it can never name the neighbouring day. */
        @AuraEnabled
        public String dayLabel;

        /** The day itself. Serialises to the LWC as an ISO "yyyy-mm-dd" string. */
        @AuraEnabled
        public Date isoDate;

        /** Sum of Expected_Amount__c across every batch dated that day. 0.00 when there were none. */
        @AuraEnabled
        public Decimal expectedAmount;

        /** Sum of Deposited_Amount__c across the same batches. 0.00 when there were none. */
        @AuraEnabled
        public Decimal depositedAmount;

        /**
         * depositedAmount less expectedAmount, computed rather than summed: Variance__c is a formula
         * and a formula field cannot be aggregated in SOQL. Blanks count as zero on both sides,
         * which is exactly what the deployed formula does, so the chart and the table agree.
         */
        @AuraEnabled
        public Decimal variance;

        public SettlementTrendPoint(Date day, Decimal expectedAmount, Decimal depositedAmount) {
            this.isoDate = day;
            this.dayLabel = labelForDay(day);
            this.expectedAmount = money(expectedAmount);
            this.depositedAmount = money(depositedAmount);
            this.variance = money(this.depositedAmount - this.expectedAmount);
        }
    }

    // ================================================================================
    // DEPLOYED PICKLIST VALUES
    // objects/Settlement_Batch__c/fields/Reconciliation_Status__c.field-meta.xml (required,
    // restricted) and objects/Payment__c/fields/Status__c.field-meta.xml (required, restricted).
    // The reconciliation value set is owned by PayForceSettlementService and reused from there
    // rather than retyped, so the filter and the verdict can never disagree about what is legal.
    // ================================================================================

    private static final Set<String> RECONCILIATION_STATUSES = PayForceSettlementService.RECONCILIATION_STATUSES;

    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';

    // ================================================================================
    // PAGING AND QUERY SHAPE
    // ================================================================================

    private static final Integer DEFAULT_PAGE_SIZE = 25;
    private static final Integer MIN_PAGE_SIZE = 1;
    private static final Integer MAX_PAGE_SIZE = 200;
    private static final Integer FIRST_PAGE_NUMBER = 1;

    /** Platform ceiling on SOQL OFFSET. Asking for more is a runtime QueryException, not an empty page. */
    private static final Integer MAX_QUERY_OFFSET = 2000;

    /** Trend window, matching the dashboard's revenue chart so the two views cover the same span. */
    private static final Integer TREND_DEFAULT_DAYS = 30;
    private static final Integer TREND_MAX_DAYS = 90;
    private static final Integer TREND_MIN_DAYS = 1;

    private static final Integer MONEY_SCALE = 2;
    private static final Decimal ZERO_MONEY = 0.00;

    private static final String SETTLEMENT_OBJECT_API_NAME = 'Settlement_Batch__c';

    /** One of the ten values allowed on Audit_Log__c.Event_Type__c. A reconcile edits a record. */
    private static final String AUDIT_EVENT_UPDATE = 'Update';

    /**
     * The single field list behind every SettlementRow. Written unprefixed: the org's GatewayForce
     * namespace is resolved by the query compiler exactly as it is for a static query.
     */
    private static final String ROW_FIELDS =
        'Id, Name, Batch_Date__c, Gateway__c, Expected_Amount__c, Deposited_Amount__c, ' +
        'Variance__c, Reconciliation_Status__c, Merchant__c, Merchant__r.Name';

    /** Newest payout first, with the batch number as a deterministic tie-break for same-day rows. */
    private static final String ROW_ORDER_BY = ' ORDER BY Batch_Date__c DESC, Name DESC';

    // Bind keys. Named constants so a clause fragment and its bind can never drift apart.
    private static final String BIND_STATUS = 'statusFilter';
    private static final String BIND_ROW_LIMIT = 'rowLimit';
    private static final String BIND_ROW_OFFSET = 'rowOffset';
    private static final String BIND_BATCH_ID = 'batchId';

    /** A compile-time literal. No code path puts a caller-supplied character into this string. */
    private static final String STATUS_CLAUSE = 'Reconciliation_Status__c = :' + BIND_STATUS;

    // ================================================================================
    // USER-FACING MESSAGES
    // No apostrophes in any String.format template - MessageFormat reads a single quote as an
    // escape and would swallow the placeholder beside it.
    // ================================================================================

    private static final String LIST_FAILED_MESSAGE = 'The settlement list could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String TREND_FAILED_MESSAGE = 'The settlement chart could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String UNKNOWN_STATUS_TEMPLATE = 'The value "{0}" is not a valid reconciliation status filter. Choose one of: {1}.';

    private static final String BATCH_ID_REQUIRED_MESSAGE = 'Select a settlement batch before reconciling it.';

    private static final String BATCH_NOT_FOUND_MESSAGE = 'That settlement batch no longer exists, or you do not have access to it.';

    private static final String RECONCILE_FAILED_MESSAGE = 'That settlement batch could not be reconciled. Please try again, and contact your administrator if it keeps failing.';

    private static final String ROW_LOAD_FAILED_MESSAGE = 'The settlement batch was reconciled, but the updated row could not be loaded. Refresh the list to see it.';

    // ================================================================================
    // getSettlements
    // ================================================================================

    /**
     * One filtered, sorted, paged page of the settlements table.
     *
     * @param status     one deployed Reconciliation_Status__c value (Pending, Reconciled, Mismatch),
     *                   or blank for every status. Matching is case-insensitive; a value that is not
     *                   deployed is rejected by name rather than silently returning an empty table
     *                   that looks like missing data.
     * @param pageNumber 1-based. Null, zero or negative becomes page 1; a page past the end of the
     *                   result set, or past the SOQL OFFSET ceiling, is clamped down to the last page
     *                   that can actually be served.
     * @param pageSize   clamped to 1..200. Null becomes 25.
     *
     * @return a PayForcePage whose `records` hold SettlementRow instances and whose `totalCount` is
     *         the size of the whole filtered result set, not of this page.
     */
    @AuraEnabled(cacheable=true)
    public static PayForcePage getSettlements(String status, Integer pageNumber, Integer pageSize) {
        // Argument validation runs before the try so its specific, actionable message is not
        // rewritten into the generic failure by the handler below.
        String resolvedStatus = canonicalStatus(status);

        Integer resolvedPageSize = clampPageSize(pageSize);
        Integer requestedPage = (pageNumber == null || pageNumber < FIRST_PAGE_NUMBER) ? FIRST_PAGE_NUMBER : pageNumber;

        Map<String, Object> filterBinds = new Map<String, Object>();
        if (resolvedStatus != null) {
            filterBinds.put(BIND_STATUS, resolvedStatus);
        }
        // Derived from the bind map, so the fragment can never be present without its bind and the
        // bind can never be present without its fragment - Database.queryWithBinds rejects both.
        String whereClause = filterBinds.containsKey(BIND_STATUS) ? ' WHERE ' + STATUS_CLAUSE : '';

        try {
            Integer totalCount = Database.countQueryWithBinds(
                'SELECT COUNT() FROM Settlement_Batch__c' + whereClause,
                filterBinds,
                AccessLevel.USER_MODE
            );

            Integer resolvedPage = clampPageNumber(requestedPage, totalCount, resolvedPageSize);
            Integer rowOffset = (resolvedPage - FIRST_PAGE_NUMBER) * resolvedPageSize;

            Map<String, Object> pageBinds = new Map<String, Object>(filterBinds);
            pageBinds.put(BIND_ROW_LIMIT, resolvedPageSize);
            pageBinds.put(BIND_ROW_OFFSET, rowOffset);

            List<Settlement_Batch__c> batches = (List<Settlement_Batch__c>) Database.queryWithBinds(
                'SELECT ' +
                    ROW_FIELDS +
                    ' FROM Settlement_Batch__c' +
                    whereClause +
                    ROW_ORDER_BY +
                    ' LIMIT :' +
                    BIND_ROW_LIMIT +
                    ' OFFSET :' +
                    BIND_ROW_OFFSET,
                pageBinds,
                AccessLevel.USER_MODE
            );

            return pageOf(batches, totalCount, resolvedPage, resolvedPageSize);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceSettlementController.getSettlements failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(LIST_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // getSettlementTrend
    // ================================================================================

    /**
     * Expected against deposited, one point per day, oldest first, with no gaps.
     *
     * Batches are bucketed on Batch_Date__c - a deployed, required Date field, so no timezone
     * conversion is involved and no batch can fall out of the window for want of a timestamp.
     *
     * @param days how many days to cover, including today. Null or below 1 becomes 30; anything
     *             above 90 is capped at 90, matching the cap the dashboard's revenue trend uses so
     *             the two charts can sit side by side over the same span.
     * @return exactly `days` points, oldest first, never null.
     */
    @AuraEnabled(cacheable=true)
    public static List<SettlementTrendPoint> getSettlementTrend(Integer days) {
        try {
            Integer span = clampToRange(days, TREND_MIN_DAYS, TREND_MAX_DAYS, TREND_DEFAULT_DAYS);

            Date lastDay = Date.today();
            Date firstDay = lastDay.addDays(-(span - 1));

            Map<Date, Decimal> expectedByDay = new Map<Date, Decimal>();
            Map<Date, Decimal> depositedByDay = new Map<Date, Decimal>();

            // Bounded at both ends: a batch dated in the future is real - a payout can be scheduled -
            // but it has no point to land on in a window that ends today, so it is left out of the
            // query rather than summed into a bucket nothing renders.
            for (AggregateResult row : [
                SELECT
                    Batch_Date__c batchDay,
                    SUM(Expected_Amount__c) expectedTotal,
                    SUM(Deposited_Amount__c) depositedTotal
                FROM Settlement_Batch__c
                WHERE Batch_Date__c >= :firstDay AND Batch_Date__c <= :lastDay
                GROUP BY Batch_Date__c
            ]) {
                // Read by alias, never by field name: an unaliased column would come back keyed
                // GatewayForce__Batch_Date__c in this org.
                Date bucket = (Date) row.get('batchDay');
                if (bucket == null) {
                    // Batch_Date__c is required on the deployed object, so this cannot happen through
                    // the UI or the API. Skipped rather than trusted: an unkeyable bucket could only
                    // corrupt a point.
                    continue;
                }
                expectedByDay.put(bucket, toDecimal(row.get('expectedTotal')));
                depositedByDay.put(bucket, toDecimal(row.get('depositedTotal')));
            }

            List<SettlementTrendPoint> points = new List<SettlementTrendPoint>();
            for (Integer offset = 0; offset < span; offset++) {
                Date day = firstDay.addDays(offset);
                points.add(new SettlementTrendPoint(day, expectedByDay.get(day), depositedByDay.get(day)));
            }
            return points;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceSettlementController.getSettlementTrend failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw auraError(TREND_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // reconcileBatch
    // ================================================================================

    /**
     * Judges one batch against its deposit and records the verdict.
     *
     * Not cacheable - it writes (UNIVERSAL RULE 4).
     *
     * The comparison itself belongs to PayForceSettlementService and is not repeated here; this
     * method exists to translate the service's failures into something a user can read, to write the
     * audit row for the operator action, and to hand back the one row the table needs to refresh.
     *
     * The audit is written after the verdict is persisted and before the row is re-read, and it is
     * written whether or not the verdict changed: an operator asking GatewayForce to re-check a payout is
     * an event worth having in the trail even when the answer is the same as last time.
     *
     * @return the batch as it now stands, so the caller can refresh one row instead of re-querying
     *         the whole table.
     */
    @AuraEnabled
    public static SettlementRow reconcileBatch(Id batchId) {
        if (batchId == null) {
            throw auraError(BATCH_ID_REQUIRED_MESSAGE);
        }

        Settlement_Batch__c reconciled = null;
        try {
            reconciled = PayForceSettlementService.reconcile(batchId);
        } catch (PayForceSettlementService.SettlementException e) {
            // Already written for a user to read: a missing batch, an id of the wrong type.
            throw auraError(e.getMessage());
        } catch (Exception e) {
            // A DML or FLS failure. The diagnosis stays in the debug log.
            System.debug(
                LoggingLevel.ERROR,
                'PayForceSettlementController.reconcileBatch could not reconcile ' +
                    batchId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(RECONCILE_FAILED_MESSAGE);
        }

        // Amounts and an autonumber only. No token, no credential, nothing sensitive in an audit row.
        PayForceAuditLogger.log(
            AUDIT_EVENT_UPDATE,
            reconciled.Id,
            SETTLEMENT_OBJECT_API_NAME,
            reconcileAuditDetail(reconciled)
        );

        return loadRow(reconciled.Id);
    }

    // ================================================================================
    // QUERY HELPERS
    // ================================================================================

    /** Shapes a list of batches into a page, deriving the transaction counts for it in one query. */
    private static PayForcePage pageOf(
        List<Settlement_Batch__c> batches,
        Integer totalCount,
        Integer pageNumber,
        Integer pageSize
    ) {
        Map<String, Integer> countByMerchantDay = transactionCountsFor(batches);

        // Built as List<Object> from the start: Apex collections are invariant, so a
        // List<SettlementRow> cannot be handed to the PayForcePage constructor.
        List<Object> rows = new List<Object>();
        for (Settlement_Batch__c batch : batches) {
            rows.add(new SettlementRow(batch, countByMerchantDay.get(keyFor(batch.Merchant__c, batch.Batch_Date__c))));
        }
        return new PayForcePage(rows, totalCount, pageNumber, pageSize);
    }

    /** Re-reads one batch with the full row field list, after the service has written its verdict. */
    private static SettlementRow loadRow(Id batchId) {
        List<Settlement_Batch__c> found = null;
        try {
            found = (List<Settlement_Batch__c>) Database.queryWithBinds(
                'SELECT ' + ROW_FIELDS + ' FROM Settlement_Batch__c WHERE Id = :' + BIND_BATCH_ID + ' LIMIT 1',
                new Map<String, Object>{ BIND_BATCH_ID => batchId },
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceSettlementController.loadRow could not read settlement batch ' +
                    batchId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(ROW_LOAD_FAILED_MESSAGE);
        }

        if (found.isEmpty()) {
            throw auraError(BATCH_NOT_FOUND_MESSAGE);
        }

        Map<String, Integer> countByMerchantDay = transactionCountsFor(found);
        Settlement_Batch__c batch = found[0];
        return new SettlementRow(batch, countByMerchantDay.get(keyFor(batch.Merchant__c, batch.Batch_Date__c)));
    }

    /**
     * Captured payments per merchant per day, for the merchants and the date span on this page.
     *
     * One aggregate serves the whole page: grouping by merchant and by settlement day costs a single
     * query where a count per row would cost one per row, which is the loop UNIVERSAL RULE 1 forbids.
     * The window is the span of batch dates actually on the page, so a page of recent batches reads a
     * few days rather than the whole history.
     *
     * The day is DAY_ONLY(convertTimezone(Processed_Date__c)) - the running user's local day, the
     * same frame the absolute window bounds are built in and the same frame Batch_Date__c is read in,
     * so the three agree about where a day starts.
     *
     * Failures are swallowed on purpose. See the header: an unavailable derived count degrades to 0
     * rather than taking the settlements table down with it.
     *
     * @return counts keyed by merchant Id and day, through keyFor(). Empty when there is nothing to
     *         count or when the count could not be computed.
     */
    private static Map<String, Integer> transactionCountsFor(List<Settlement_Batch__c> batches) {
        Map<String, Integer> countByMerchantDay = new Map<String, Integer>();
        if (batches == null || batches.isEmpty()) {
            return countByMerchantDay;
        }

        Set<Id> merchantIds = new Set<Id>();
        Date earliest = null;
        Date latest = null;
        for (Settlement_Batch__c batch : batches) {
            if (batch.Merchant__c == null || batch.Batch_Date__c == null) {
                continue;
            }
            merchantIds.add(batch.Merchant__c);
            if (earliest == null || batch.Batch_Date__c < earliest) {
                earliest = batch.Batch_Date__c;
            }
            if (latest == null || batch.Batch_Date__c > latest) {
                latest = batch.Batch_Date__c;
            }
        }
        if (merchantIds.isEmpty()) {
            return countByMerchantDay;
        }

        // Local midnight to local midnight, the upper bound exclusive, so a payment stamped at
        // exactly 00:00:00.000 the next day is counted once, on the next day.
        DateTime windowStart = DateTime.newInstance(earliest, Time.newInstance(0, 0, 0, 0));
        DateTime windowEnd = DateTime.newInstance(latest, Time.newInstance(0, 0, 0, 0)).addDays(1);

        try {
            for (AggregateResult row : [
                SELECT
                    Merchant__c merchantKey,
                    DAY_ONLY(convertTimezone(Processed_Date__c)) settledDay,
                    COUNT(Id) paymentCount
                FROM Payment__c
                WHERE
                    Status__c = :PAYMENT_STATUS_CAPTURED
                    AND Merchant__c IN :merchantIds
                    AND Processed_Date__c >= :windowStart
                    AND Processed_Date__c < :windowEnd
                GROUP BY Merchant__c, DAY_ONLY(convertTimezone(Processed_Date__c))
            ]) {
                Id merchantKey = (Id) row.get('merchantKey');
                Date settledDay = (Date) row.get('settledDay');
                if (merchantKey == null || settledDay == null) {
                    continue;
                }
                countByMerchantDay.put(keyFor(merchantKey, settledDay), toInteger(row.get('paymentCount')));
            }
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceSettlementController.transactionCountsFor could not derive counts - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage() +
                    '. Rows will report a transaction count of 0.'
            );
            return new Map<String, Integer>();
        }
        return countByMerchantDay;
    }

    /**
     * Composite key for the merchant-and-day map. String.valueOf(Date) is the locale-independent
     * ISO form, so the same day always produces the same key.
     */
    private static String keyFor(Id merchantId, Date day) {
        if (merchantId == null || day == null) {
            return '';
        }
        return String.valueOf(merchantId) + '|' + String.valueOf(day);
    }

    // ================================================================================
    // ARGUMENT HELPERS
    // ================================================================================

    /**
     * Resolves the status filter to the exact value deployed on the restricted picklist.
     *
     * Blank means "no filter" and returns null. Anything else is matched case-insensitively and
     * returned in its deployed casing, so "mismatch" filters on Mismatch. A value that is not
     * deployed is rejected here, naming what is legal, rather than being bound into the query and
     * coming back as a silently empty table.
     */
    private static String canonicalStatus(String supplied) {
        if (String.isBlank(supplied)) {
            return null;
        }
        String trimmed = supplied.trim();
        for (String deployed : RECONCILIATION_STATUSES) {
            if (deployed.equalsIgnoreCase(trimmed)) {
                return deployed;
            }
        }
        List<String> allowed = new List<String>(RECONCILIATION_STATUSES);
        allowed.sort();
        throw auraError(
            String.format(UNKNOWN_STATUS_TEMPLATE, new List<String>{ trimmed, String.join(allowed, ', ') })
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
     * OFFSET above 2000 at all - page 500 at a page size of 25 would ask for OFFSET 12475 and throw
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
        // Widened by assignment rather than by cast, so the compiler does the conversion.
        Long requested = requestedPage;
        Long resolved = Math.min(requested, highestServeablePage);
        return resolved.intValue();
    }

    /**
     * Clamps a client-supplied size onto a legal range.
     * Null, or anything below `minimum`, falls back to `fallback` rather than to `minimum`: a caller
     * that sent 0 or a negative almost certainly meant "you decide", and a one-day chart is a worse
     * guess than the documented default.
     */
    @TestVisible
    private static Integer clampToRange(Integer supplied, Integer minimum, Integer maximum, Integer fallback) {
        if (supplied == null || supplied < minimum) {
            return fallback;
        }
        return (supplied > maximum) ? maximum : supplied;
    }

    // ================================================================================
    // SMALL HELPERS
    // ================================================================================

    /** Audit detail for a reconciliation. Amounts and an autonumber; nothing sensitive. */
    private static String reconcileAuditDetail(Settlement_Batch__c batch) {
        return 'Reconciled settlement batch ' +
            batch.Name +
            ' dated ' +
            String.valueOf(batch.Batch_Date__c) +
            '. Expected ' +
            String.valueOf(money(batch.Expected_Amount__c)) +
            ', deposited ' +
            String.valueOf(money(batch.Deposited_Amount__c)) +
            ', variance ' +
            String.valueOf(money(batch.Variance__c)) +
            '. Reconciliation status is now ' +
            String.valueOf(batch.Reconciliation_Status__c) +
            '.';
    }

    /** Null-safe currency normalisation. Every money figure leaves this class at two decimals. */
    private static Decimal money(Decimal value) {
        return ((value == null) ? ZERO_MONEY : value).setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
    }

    /**
     * Short axis label for a day, e.g. "24 Aug".
     * Built with newInstanceGmt/formatGmt rather than the local-timezone pair: a Date has no time of
     * day, and formatting it through the user's timezone can slide the rendered label onto the
     * neighbouring day. Noon GMT is far enough from either midnight that no offset can move it.
     */
    private static String labelForDay(Date day) {
        if (day == null) {
            return '';
        }
        return DateTime.newInstanceGmt(day, Time.newInstance(12, 0, 0, 0)).formatGmt('dd MMM');
    }

    /** SUM() returns null for an empty group; every caller here wants 0.00 instead. */
    private static Decimal toDecimal(Object aggregateValue) {
        if (aggregateValue == null) {
            return ZERO_MONEY;
        }
        return (Decimal) aggregateValue;
    }

    /** COUNT() is an Integer, but stays null-safe for symmetry with toDecimal. */
    private static Integer toInteger(Object aggregateValue) {
        if (aggregateValue == null) {
            return 0;
        }
        return (Integer) aggregateValue;
    }

    /**
     * UNIVERSAL RULE 5, in one place.
     *
     * setMessage is called as well as the constructor because AuraHandledException reports
     * "Script-thrown exception" from getMessage() in several contexts otherwise - including inside a
     * test, which would make every message assertion in PayForceSettlementControllerTest vacuous.
     */
    private static AuraHandledException auraError(String message) {
        AuraHandledException error = new AuraHandledException(message);
        error.setMessage(message);
        return error;
    }
}