/**
 * PayForceSettlementService
 * -------------------------
 * The settlement half of GatewayForce: turning a day of captured payments into an expected payout, and
 * judging that expectation against what the gateway actually deposited.
 *
 * PUBLIC SURFACE
 *   reconcile(batchId)                        -> Settlement_Batch__c   one batch, judged
 *   reconcileAll(batchIds)                    -> Map<Id, Settlement_Batch__c>  the whole set, judged
 *   buildBatchForDate(merchantId, batchDate)  -> Settlement_Batch__c   one merchant-day, summed
 *   buildBatchesForDate(merchantIds, date)    -> Map<Id, Settlement_Batch__c>  many merchants, summed
 *
 *   The singular methods are thin wrappers over the plural ones, so there is exactly one
 *   implementation of each behaviour and the bulk path is the path that is always exercised.
 *
 * THE RECONCILIATION RULE  (fixed by the backend contract, asserted by PayForceSettlementServiceTest)
 *   Expected_Amount__c and Deposited_Amount__c are compared at two decimal places. Equal is
 *   Reconciled; anything else is Mismatch. There is no third outcome: Pending means "not yet
 *   judged", so reconcile never puts a batch back into it.
 *
 *   A blank amount counts as zero, which is not a guess - Variance__c is the deployed formula
 *   `Deposited_Amount__c - Expected_Amount__c` with formulaTreatBlanksAs BlankAsZero, so treating a
 *   null any other way would make this verdict disagree with the variance shown beside it. Two
 *   consequences follow, and both are deliberate:
 *     - expected 500.00 with no deposit posted yet is a Mismatch, because 500.00 is still owed;
 *     - a batch with neither amount is Reconciled, because nothing was expected and nothing landed.
 *
 *   Rounding happens once, at two decimal places, HALF_UP, before the comparison. Both fields are
 *   deployed as Currency(16,2) so the database has already rounded anything stored, but the guard
 *   is applied here as well so that an in-memory record built by a caller is judged by the same
 *   rule as one that came back from a query.
 *
 * WHAT buildBatchForDate COUNTS
 *   Captured Payment__c only, per the contract - a hold (Authorized) is not money, and Failed,
 *   Voided and Pending never moved any. Refunded and Partially Refunded payments were captured at
 *   some point but the refund is a separate movement that settles in its own batch, so counting
 *   them here would double count the original capture.
 *
 *   The day is anchored on Processed_Date__c - the moment the money actually moved - and not on
 *   CreatedDate, because a payment recorded at 23:59 and captured after midnight belongs in the
 *   payout for the day it settled. The window runs from local midnight to local midnight, which is
 *   the frame Date.today() and the deployed Date field Batch_Date__c both work in.
 *
 *   A Captured payment carrying no Processed_Date__c falls outside every window and is therefore
 *   in no batch. That is a data-quality problem rather than a settlement one - every GatewayForce
 *   capture path stamps the field - and it is called out here so the omission is a known one.
 *
 *   A merchant-day with nothing captured still gets a batch, at Expected_Amount__c 0.00. Callers
 *   can then rely on the postcondition "after this call a batch exists for that merchant and date"
 *   instead of null-checking, and a zero-expected batch is a real statement: nothing was owed.
 *
 *   Only Expected_Amount__c is written on an existing batch. Deposited_Amount__c is the bank's
 *   side of the ledger and is never touched here. The one exception to leaving the rest alone is
 *   the verdict: if the expected amount actually changes, any Reconciled or Mismatch already on the
 *   record was computed against a number that no longer holds, so it is cleared back to Pending and
 *   left for reconcile() to decide again. A batch whose expected amount is unchanged is not written
 *   at all, so re-running the build is free.
 *
 * BULK AND LIMITS  (UNIVERSAL RULE 1 - nothing queries or writes inside a loop)
 *   reconcileAll         exactly 1 SOQL, and at most 1 DML however many batches are passed. A batch
 *                        already carrying the right verdict is not written, so a no-op run costs
 *                        zero DML.
 *   buildBatchesForDate  2 SOQL, plus 1 more only when a merchant needs a batch created (to read
 *                        the gateway brand off its active connection), and at most 2 DML - one
 *                        insert for the new batches, one update for the changed ones.
 *
 *   reconcileAll deliberately writes no audit row. PayForceAuditLogger.log performs one insert per
 *   call, so auditing per batch would put DML inside the loop this method exists to avoid. The
 *   interactive caller - PayForceSettlementController.reconcileBatch - audits its single record
 *   instead, which is where the operator action actually happened.
 *
 * NAMESPACE  (the trap that has already broken this build once)
 *   The org carries the GatewayForce prefix, so getPopulatedFieldsAsMap(), Schema.getGlobalDescribe()
 *   and sObject.get('Field__c') all come back keyed GatewayForce__Field__c and a bare name silently
 *   misses. Nothing in this class uses any of them: every field read is direct, compile-checked
 *   access (batch.Expected_Amount__c), and every aggregate column carries an explicit SOQL alias
 *   read back by that alias (row.get('merchantKey')). An alias is a token chosen by the query
 *   author and is never namespaced, so it is safe in a namespaced org and an unmanaged one alike.
 *
 * SECURITY
 *   Every record read and every write runs through AccessLevel.USER_MODE, so field-level security
 *   is enforced on top of sharing. The two aggregate queries are the documented exception: they run
 *   in the default mode because they return no field value to any caller - only a SUM and the
 *   grouping key that scopes it - and `with sharing` still decides which rows are summed at all.
 *
 *   Because the writes are user-mode, a scheduled or batch caller must run as a user who actually
 *   holds edit on Settlement_Batch__c; the Automated Process user does not.
 *
 *   No card number, CVV, expiry or gateway secret is read, derived, stored or logged anywhere in
 *   this class. The only gateway detail it touches is the Gateway_Name__c brand picklist.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. Settlement figures are money, per merchant, and a user
 *   must only ever see a batch their sharing rules already let them read. Settlement_Batch__c is
 *   ControlledByParent, so its visibility follows Merchant__c.
 *
 * FIELD PROVENANCE
 *   Every API name and picklist value below was read out of
 *   objects/Settlement_Batch__c/fields/, objects/Payment__c/fields/ and
 *   objects/Gateway_Connection__c/fields/. Nothing is guessed. Variance__c is a formula and is
 *   never written. Settlement_Batch__c.Name is an SB-{00000} AutoNumber and is never set.
 *   There is no transaction-count field on Settlement_Batch__c - see the controller for how that
 *   figure is derived.
 */
public with sharing class PayForceSettlementService {
    /**
     * Raised when a caller asks for something that cannot be done: a missing id, an id of the wrong
     * sObject type, a batch that does not exist. A named exception rather than a bare one so
     * PayForceSettlementController can translate exactly these into a user-facing message and let
     * everything else fall through to its generic handler.
     */
    public class SettlementException extends Exception {
    }

    // ================================================================================
    // DEPLOYED PICKLIST VALUES
    // Settlement_Batch__c.Reconciliation_Status__c is required and restricted:
    // objects/Settlement_Batch__c/fields/Reconciliation_Status__c.field-meta.xml.
    // ================================================================================

    /** The declared default. Means "not yet judged" - reconcile() never returns a batch to it. */
    public static final String STATUS_PENDING = 'Pending';

    /** Expected and deposited agree to two decimal places. */
    public static final String STATUS_RECONCILED = 'Reconciled';

    /** They do not. The size and direction of the gap is on the Variance__c formula. */
    public static final String STATUS_MISMATCH = 'Mismatch';

    /** The whole deployed value set. Read-only - callers must not mutate it. */
    public static final Set<String> RECONCILIATION_STATUSES = new Set<String>{
        STATUS_PENDING,
        STATUS_RECONCILED,
        STATUS_MISMATCH
    };

    /** objects/Payment__c/fields/Status__c.field-meta.xml. The only status that is settled money. */
    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';

    /**
     * Settlement_Batch__c.Gateway__c is restricted, and its value set is character-for-character the
     * value set of Gateway_Connection__c.Gateway_Name__c - both field files were read and compared.
     * A brand copied from a connection is therefore always legal, and it is checked against this set
     * anyway so that a future divergence between the two picklists cannot turn a batch build into an
     * INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST at DML time.
     */
    private static final Set<String> GATEWAY_VALUES = new Set<String>{
        'Stripe',
        'Authorize.Net',
        'PayPal',
        'Braintree',
        'Adyen',
        'Square',
        'Razorpay',
        'Other'
    };

    // ================================================================================
    // MONEY
    // ================================================================================

    /** Both amount fields are deployed as Currency(16,2). Every comparison happens at that scale. */
    private static final Integer MONEY_SCALE = 2;

    private static final Decimal ZERO_MONEY = 0.00;

    // ================================================================================
    // MESSAGES
    // No apostrophes in any String.format template - MessageFormat reads a single quote as an
    // escape and would swallow the placeholder beside it.
    // ================================================================================

    private static final String BATCH_ID_REQUIRED = 'A settlement batch is required before it can be reconciled.';

    private static final String BATCH_ID_WRONG_TYPE = 'The record {0} is not a settlement batch.';

    private static final String BATCH_NOT_FOUND = 'That settlement batch no longer exists, or you do not have access to it.';

    private static final String MERCHANT_ID_REQUIRED = 'A merchant is required before a settlement batch can be built.';

    private static final String MERCHANT_ID_WRONG_TYPE = 'The record {0} is not a merchant.';

    private static final String BATCH_DATE_REQUIRED = 'A batch date is required before a settlement batch can be built.';

    private static final String BATCH_NOT_BUILT = 'The settlement batch for that merchant and date could not be built.';

    // ================================================================================
    // reconcile
    // ================================================================================

    /**
     * Judges one settlement batch and persists the verdict.
     *
     * Delegates to reconcileAll so there is a single implementation of the rule; the cost is one
     * query and at most one update, exactly as the bulk path would spend on a set of one.
     *
     * @param batchId the Settlement_Batch__c to judge. Required.
     * @return the batch as it now stands - the queried record with the new Reconciliation_Status__c
     *         applied in memory, so the caller does not have to re-query to see the verdict. The
     *         amount fields and Variance__c are untouched by reconciliation, so the values on the
     *         returned record are current.
     * @throws SettlementException when the id is null, is not a Settlement_Batch__c id, or resolves
     *         to no record the running user can see.
     */
    public static Settlement_Batch__c reconcile(Id batchId) {
        if (batchId == null) {
            throw new SettlementException(BATCH_ID_REQUIRED);
        }
        // Id.getSObjectType() is resolved from the key prefix in memory - no describe call, no query,
        // and no namespace exposure. Catching the wrong type here turns a confusing empty result into
        // a sentence that names the actual problem.
        if (batchId.getSObjectType() != Settlement_Batch__c.SObjectType) {
            throw new SettlementException(String.format(BATCH_ID_WRONG_TYPE, new List<String>{ String.valueOf(batchId) }));
        }

        Settlement_Batch__c reconciled = reconcileAll(new Set<Id>{ batchId }).get(batchId);
        if (reconciled == null) {
            // Deleted, or filtered out by sharing. The same message either way: distinguishing them
            // would tell a user that a record they cannot see exists.
            throw new SettlementException(BATCH_NOT_FOUND);
        }
        return reconciled;
    }

    /**
     * Judges every batch in the set: one query, one update, whatever the size of the set.
     *
     * A batch that already carries the verdict its amounts imply is left out of the update list, so
     * re-running a reconciliation over a settled book costs no DML at all. The returned map still
     * carries it, because the caller asked what the verdict is, not what changed.
     *
     * @param batchIds the batches to judge. Null or empty returns an empty map without spending a
     *        query - a caller that filtered its own input down to nothing should not pay for it.
     * @return every batch that was found, keyed by Id, each carrying its new verdict in memory. An
     *         id that resolves to no visible record is simply absent from the map.
     */
    public static Map<Id, Settlement_Batch__c> reconcileAll(Set<Id> batchIds) {
        Map<Id, Settlement_Batch__c> reconciledById = new Map<Id, Settlement_Batch__c>();
        if (batchIds == null || batchIds.isEmpty()) {
            return reconciledById;
        }

        List<Settlement_Batch__c> found = [
            SELECT
                Id,
                Name,
                Merchant__c,
                Batch_Date__c,
                Gateway__c,
                Expected_Amount__c,
                Deposited_Amount__c,
                Variance__c,
                Reconciliation_Status__c
            FROM Settlement_Batch__c
            WHERE Id IN :batchIds
            WITH USER_MODE
        ];

        List<Settlement_Batch__c> toUpdate = new List<Settlement_Batch__c>();
        for (Settlement_Batch__c batch : found) {
            String verdict = verdictFor(batch.Expected_Amount__c, batch.Deposited_Amount__c);

            if (batch.Reconciliation_Status__c != verdict) {
                // A sparse, two-field record rather than the queried one: user-mode DML checks
                // field-level security on every field it is handed, and there is no reason to demand
                // edit access to the batch date or the amounts just to stamp a verdict.
                toUpdate.add(new Settlement_Batch__c(Id = batch.Id, Reconciliation_Status__c = verdict));
            }

            // Keep the in-memory copy in step with what is about to be written, so the caller gets
            // the new verdict without a second query.
            batch.Reconciliation_Status__c = verdict;
            reconciledById.put(batch.Id, batch);
        }

        if (!toUpdate.isEmpty()) {
            Database.update(toUpdate, AccessLevel.USER_MODE);
        }
        return reconciledById;
    }

    // ================================================================================
    // buildBatchForDate
    // ================================================================================

    /**
     * Sums one merchant's captured payments for one day into that day's settlement batch, creating
     * the batch if it does not exist yet.
     *
     * Delegates to buildBatchesForDate for the same reason reconcile delegates: one implementation,
     * and the bulk path is the tested path.
     *
     * @param merchantId the merchant whose payments are being settled. Required.
     * @param batchDate  the settlement day, in the running user's timezone. Required.
     * @return the batch for that merchant and date, always non-null on a successful call, carrying
     *         the new Expected_Amount__c.
     * @throws SettlementException when either argument is missing, when merchantId is not a
     *         Merchant__c id, or when the batch could not be produced.
     */
    public static Settlement_Batch__c buildBatchForDate(Id merchantId, Date batchDate) {
        if (merchantId == null) {
            throw new SettlementException(MERCHANT_ID_REQUIRED);
        }
        if (merchantId.getSObjectType() != Merchant__c.SObjectType) {
            throw new SettlementException(
                String.format(MERCHANT_ID_WRONG_TYPE, new List<String>{ String.valueOf(merchantId) })
            );
        }
        if (batchDate == null) {
            throw new SettlementException(BATCH_DATE_REQUIRED);
        }

        Settlement_Batch__c built = buildBatchesForDate(new Set<Id>{ merchantId }, batchDate).get(merchantId);
        if (built == null) {
            // Unreachable on a successful run - the plural method produces one batch per merchant id
            // it was given, and a failure to insert throws a DmlException rather than returning null.
            // Guarded anyway so a future change cannot hand a caller a silent null.
            throw new SettlementException(BATCH_NOT_BUILT);
        }
        return built;
    }

    /**
     * The bulk engine behind buildBatchForDate: many merchants, one day, no query or DML in a loop.
     *
     * Order of work:
     *   1. one aggregate over Captured Payment__c, grouped by merchant, across the day window;
     *   2. one query for the batches that already exist for those merchants on that date;
     *   3. one query for the active gateway connection of each merchant that needs a new batch,
     *      skipped entirely when every merchant already has one;
     *   4. one insert for the new batches and one update for the changed ones, both skipped when
     *      there is nothing in them.
     *
     * A merchant with two batches on the same date - which nothing in the deployed metadata
     * prevents - has its oldest batch treated as the canonical one and the duplicates left
     * untouched, rather than the sum being written to an arbitrary one of them.
     *
     * @param merchantIds the merchants to build for. Null or empty returns an empty map unspent.
     * @param batchDate   the settlement day. Required even when the merchant set is empty, because a
     *                    missing date is a caller bug either way.
     * @return one batch per merchant id supplied, keyed by merchant Id.
     */
    public static Map<Id, Settlement_Batch__c> buildBatchesForDate(Set<Id> merchantIds, Date batchDate) {
        if (batchDate == null) {
            throw new SettlementException(BATCH_DATE_REQUIRED);
        }

        Map<Id, Settlement_Batch__c> batchByMerchantId = new Map<Id, Settlement_Batch__c>();
        if (merchantIds == null || merchantIds.isEmpty()) {
            return batchByMerchantId;
        }

        // Local midnight to local midnight. The upper bound is exclusive so a payment stamped at
        // exactly 00:00:00.000 the next day belongs to the next day and cannot be counted twice.
        DateTime dayStart = startOfDay(batchDate);
        DateTime dayEnd = dayStart.addDays(1);

        Map<Id, Decimal> capturedByMerchantId = new Map<Id, Decimal>();
        for (AggregateResult row : [
            SELECT Merchant__c merchantKey, SUM(Amount__c) capturedAmount
            FROM Payment__c
            WHERE
                Status__c = :PAYMENT_STATUS_CAPTURED
                AND Merchant__c IN :merchantIds
                AND Processed_Date__c >= :dayStart
                AND Processed_Date__c < :dayEnd
            GROUP BY Merchant__c
        ]) {
            // Read by alias, never by field name: an unaliased column would come back keyed
            // GatewayForce__Merchant__c in this org.
            Id merchantKey = (Id) row.get('merchantKey');
            if (merchantKey == null) {
                continue;
            }
            capturedByMerchantId.put(merchantKey, money((Decimal) row.get('capturedAmount')));
        }

        Map<Id, Settlement_Batch__c> existingByMerchantId = new Map<Id, Settlement_Batch__c>();
        for (Settlement_Batch__c batch : [
            SELECT
                Id,
                Name,
                Merchant__c,
                Batch_Date__c,
                Gateway__c,
                Expected_Amount__c,
                Deposited_Amount__c,
                Reconciliation_Status__c
            FROM Settlement_Batch__c
            WHERE Merchant__c IN :merchantIds AND Batch_Date__c = :batchDate
            WITH USER_MODE
            ORDER BY CreatedDate ASC, Name ASC
        ]) {
            // Oldest first, first one wins: a duplicate batch for the same merchant-day is left alone
            // rather than being written to at random.
            if (!existingByMerchantId.containsKey(batch.Merchant__c)) {
                existingByMerchantId.put(batch.Merchant__c, batch);
            }
        }

        Set<Id> merchantsNeedingABatch = new Set<Id>(merchantIds);
        merchantsNeedingABatch.removeAll(existingByMerchantId.keySet());
        Map<Id, String> gatewayByMerchantId = gatewayNamesFor(merchantsNeedingABatch);

        List<Settlement_Batch__c> toInsert = new List<Settlement_Batch__c>();
        List<Settlement_Batch__c> toUpdate = new List<Settlement_Batch__c>();

        for (Id merchantId : merchantIds) {
            Decimal expected = capturedByMerchantId.containsKey(merchantId)
                ? capturedByMerchantId.get(merchantId)
                : money(null);
            Settlement_Batch__c existing = existingByMerchantId.get(merchantId);

            if (existing == null) {
                Settlement_Batch__c fresh = new Settlement_Batch__c(
                    Merchant__c = merchantId,
                    Batch_Date__c = batchDate,
                    Expected_Amount__c = expected,
                    // Required and restricted. Set explicitly rather than leaning on the declared
                    // default, so the row does not depend on org configuration staying as it is.
                    Reconciliation_Status__c = STATUS_PENDING,
                    // Null when the merchant has no active connection: Gateway__c is optional.
                    Gateway__c = gatewayByMerchantId.get(merchantId)
                );
                toInsert.add(fresh);
                // Database.insert populates the Id on this same instance, so the map entry is
                // complete by the time this method returns.
                batchByMerchantId.put(merchantId, fresh);
            } else {
                if (money(existing.Expected_Amount__c) != expected) {
                    Settlement_Batch__c patch = new Settlement_Batch__c(
                        Id = existing.Id,
                        Expected_Amount__c = expected
                    );
                    existing.Expected_Amount__c = expected;

                    // The verdict on this batch was reached against an expected amount that has just
                    // changed, so it is no longer a verdict about anything. Cleared back to Pending
                    // and left for reconcile() to decide again.
                    if (existing.Reconciliation_Status__c != STATUS_PENDING) {
                        patch.Reconciliation_Status__c = STATUS_PENDING;
                        existing.Reconciliation_Status__c = STATUS_PENDING;
                    }
                    toUpdate.add(patch);
                }
                batchByMerchantId.put(merchantId, existing);
            }
        }

        if (!toInsert.isEmpty()) {
            Database.insert(toInsert, AccessLevel.USER_MODE);
        }
        if (!toUpdate.isEmpty()) {
            Database.update(toUpdate, AccessLevel.USER_MODE);
        }
        return batchByMerchantId;
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /**
     * The verdict a pair of amounts implies. Exposed to the test class so the two-decimal-place rule
     * can be pinned on values the database would have rounded before they ever reached a record -
     * Currency(16,2) storage means 500.004 can only be tested here, not through a row.
     */
    @TestVisible
    private static String verdictFor(Decimal expected, Decimal deposited) {
        return amountsMatch(expected, deposited) ? STATUS_RECONCILED : STATUS_MISMATCH;
    }

    /**
     * True when the two amounts agree at two decimal places, with a blank read as zero to match the
     * BlankAsZero treatment on the deployed Variance__c formula.
     *
     * Both operands are put on the same scale before the comparison, so the equality is exact rather
     * than a tolerance: there is no epsilon here to drift.
     */
    @TestVisible
    private static Boolean amountsMatch(Decimal expected, Decimal deposited) {
        return money(expected) == money(deposited);
    }

    /** Null-safe normalisation to the deployed Currency(16,2) scale. */
    private static Decimal money(Decimal value) {
        return ((value == null) ? ZERO_MONEY : value).setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
    }

    /** Local midnight at the start of a day - the frame Batch_Date__c and Date.today() both use. */
    private static DateTime startOfDay(Date day) {
        return DateTime.newInstance(day, Time.newInstance(0, 0, 0, 0));
    }

    /**
     * The gateway brand to stamp on a batch being created, per merchant.
     *
     * Read from the merchant's active Gateway_Connection__c, which GatewayConnectionTriggerHandler
     * already guarantees there is at most one of - the ordering and the containsKey guard below are
     * belt and braces for the moment before that rule was in place, and make the result
     * deterministic rather than dependent on query order.
     *
     * A merchant with no active connection, or one whose brand is blank or is not a value deployed
     * on Settlement_Batch__c.Gateway__c, is simply absent from the map: Gateway__c is optional, and
     * a batch with no brand is better than a batch that fails to insert.
     */
    private static Map<Id, String> gatewayNamesFor(Set<Id> merchantIds) {
        Map<Id, String> gatewayByMerchantId = new Map<Id, String>();
        if (merchantIds == null || merchantIds.isEmpty()) {
            return gatewayByMerchantId;
        }

        for (Gateway_Connection__c connection : [
            SELECT Merchant__c, Gateway_Name__c
            FROM Gateway_Connection__c
            WHERE Merchant__c IN :merchantIds AND Is_Active__c = TRUE
            WITH USER_MODE
            ORDER BY CreatedDate ASC
        ]) {
            if (connection.Merchant__c == null || String.isBlank(connection.Gateway_Name__c)) {
                continue;
            }
            if (!GATEWAY_VALUES.contains(connection.Gateway_Name__c)) {
                continue;
            }
            if (!gatewayByMerchantId.containsKey(connection.Merchant__c)) {
                gatewayByMerchantId.put(connection.Merchant__c, connection.Gateway_Name__c);
            }
        }
        return gatewayByMerchantId;
    }
}