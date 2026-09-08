/**
 * GatewayConnectionTriggerHandler
 * -------------------------------
 * THE CORE GUARDRAIL of the GatewayForce platform: a merchant may have exactly one active gateway
 * connection, and that connection is also the merchant's default. Everything downstream -
 * PayForceGatewayService.resolveActiveGateway, every authorise, every capture - trusts this
 * invariant, so it is enforced here at the data layer rather than in a screen or a flow.
 *
 * Field API names below were read from objects/Gateway_Connection__c/fields/ - nothing is guessed:
 *   Merchant__c            master-detail, required
 *   Is_Active__c           Checkbox, default false
 *   Is_Default__c          Checkbox, default false
 *   Connection_Status__c   restricted picklist: Draft, Tested, Active, Inactive
 *
 * THE FOUR RULES
 *   1. Two records in the SAME trigger set turning Is_Active__c true for the same merchant:
 *      the later ones are rejected with ERROR_MULTIPLE_ACTIVE.
 *   2. When a record turns Is_Active__c true, every OTHER connection on that merchant has
 *      Is_Active__c and Is_Default__c forced false - one SOQL for all merchants in scope,
 *      one update for all stale siblings.
 *   3. A record may only turn Is_Active__c true from Connection_Status__c Tested or Active,
 *      otherwise it is rejected with ERROR_STATUS_NOT_READY.
 *   4. Is_Default__c follows Is_Active__c: activating a record sets its Is_Default__c true,
 *      deactivating one sets it false.
 *
 * BULK SAFETY
 *   Zero SOQL and zero DML inside any loop. A 200 record insert costs exactly one query and at
 *   most one update, whether it touches one merchant or two hundred. Siblings that are themselves
 *   in the current trigger set are corrected in memory - a before context makes that free - so the
 *   DML pass only ever touches records outside the trigger set.
 *
 * SECURITY
 *   This class reads and writes flags and a status picklist only. No card number, CVV, gateway
 *   secret or credential value is read, written, logged or transmitted anywhere in it. The
 *   credential lives behind the Named Credential referenced by Named_Credential_API_Name__c.
 */
public with sharing class GatewayConnectionTriggerHandler {
    /** Rule 1 message - contract text, do not reword. */
    @TestVisible
    private static final String ERROR_MULTIPLE_ACTIVE = 'Only one gateway connection can be active per merchant.';

    /** Rule 3 message - contract text, do not reword. */
    @TestVisible
    private static final String ERROR_STATUS_NOT_READY = 'Activate this connection only after its status is Tested or Active.';

    /** Rule 3: the only two Connection_Status__c values a connection may be activated from. */
    private static final Set<String> ACTIVATABLE_STATUSES = new Set<String>{ 'Tested', 'Active' };

    /**
     * True only while this class is running its own rule 2 update. That update sets siblings
     * Is_Active__c false, which can never re-trigger any of the four rules, so the re-entrant
     * pass is skipped outright - it saves a wasted trigger run and keeps the query count constant.
     * Always cleared in a finally block so a failed update cannot leave the guardrail disarmed.
     */
    private static Boolean cascadeInProgress = false;

    /** before insert entry point. Delegated to from GatewayConnectionTrigger. */
    public static void handleBeforeInsert(List<Gateway_Connection__c> newList) {
        applyRules(newList, null);
    }

    /** before update entry point. Delegated to from GatewayConnectionTrigger. */
    public static void handleBeforeUpdate(List<Gateway_Connection__c> newList, Map<Id, Gateway_Connection__c> oldMap) {
        applyRules(newList, oldMap);
    }

    /**
     * All four rules, in three passes over the trigger set and never a query or a DML inside one.
     *
     * Pass 1 classifies every record and applies rules 3, 4 and 1.
     * Pass 2 stands down in-scope siblings of a newly activated record, in memory.
     * Pass 3 stands down stored siblings, with one query and one update for the whole trigger set.
     *
     * oldMap is null on insert. A record counts as "activating" only when Is_Active__c is true now
     * and was not true before, so an unrelated edit to an already active connection costs nothing.
     */
    private static void applyRules(List<Gateway_Connection__c> newList, Map<Id, Gateway_Connection__c> oldMap) {
        if (newList == null || newList.isEmpty() || cascadeInProgress) {
            return;
        }

        // Winner = the one record per merchant that is allowed to take the active slot in this DML.
        // Held by list index because records are not yet saved on insert and have no Id to key on.
        Map<Id, Integer> winnerIndexByMerchant = new Map<Id, Integer>();
        Set<Id> inScopeIds = new Set<Id>();

        // ---------------------------------------------------------------- pass 1: classify
        for (Integer i = 0; i < newList.size(); i++) {
            Gateway_Connection__c record = newList[i];
            if (record.Id != null) {
                inScopeIds.add(record.Id);
            }

            Boolean isActiveNow = (record.Is_Active__c == true);
            Boolean wasActiveBefore = false;
            if (oldMap != null && record.Id != null) {
                Gateway_Connection__c priorVersion = oldMap.get(record.Id);
                wasActiveBefore = (priorVersion != null && priorVersion.Is_Active__c == true);
            }

            if (!isActiveNow) {
                // Rule 4, the deactivating half: default follows active down as well as up, so a
                // merchant is never left with a default connection that is switched off.
                if (wasActiveBefore) {
                    record.Is_Default__c = false;
                }
                continue;
            }

            if (wasActiveBefore) {
                // Already the active connection and staying that way. Rules 1, 2 and 3 all speak to
                // a record TURNING active, so an unrelated field edit must not re-run the cascade.
                continue;
            }

            // ---- Rule 3: only a Tested or Active connection may be switched on.
            // Checked before rule 1 so a Draft record can never win the merchant's active slot and
            // strand a legitimate Tested record behind a duplicate-activation error.
            if (!ACTIVATABLE_STATUSES.contains(record.Connection_Status__c)) {
                record.addError(ERROR_STATUS_NOT_READY);
                continue;
            }

            // ---- Rule 4, the activating half.
            record.Is_Default__c = true;

            Id merchantId = record.Merchant__c;
            if (merchantId == null) {
                // Merchant__c is a required master-detail; the platform rejects the row on its own.
                // Nothing merchant-scoped can be reasoned about, so stop here rather than guess.
                continue;
            }

            // ---- Rule 1: first activation per merchant wins, every later one is rejected.
            if (winnerIndexByMerchant.containsKey(merchantId)) {
                record.addError(ERROR_MULTIPLE_ACTIVE);
                continue;
            }
            winnerIndexByMerchant.put(merchantId, i);
        }

        if (winnerIndexByMerchant.isEmpty()) {
            return;
        }

        // ---------------------------------------------------------------- pass 2: in-scope siblings
        // A sibling being saved in this same DML cannot be handled by the rule 2 update - updating a
        // record from inside its own before trigger is not allowed. In a before context the field
        // assignment below is enough on its own, and costs no DML at all.
        for (Integer i = 0; i < newList.size(); i++) {
            Gateway_Connection__c record = newList[i];
            if (record.Merchant__c == null) {
                continue;
            }
            Integer winnerIndex = winnerIndexByMerchant.get(record.Merchant__c);
            if (winnerIndex == null || winnerIndex == i) {
                continue;
            }
            if (record.Is_Active__c == true || record.Is_Default__c == true) {
                record.Is_Active__c = false;
                record.Is_Default__c = false;
            }
        }

        // ---------------------------------------------------------------- pass 3: stored siblings
        standDownStoredSiblings(winnerIndexByMerchant.keySet(), inScopeIds);
    }

    /**
     * Rule 2 for records already in the database: one SOQL across every merchant in scope, then one
     * update across every stale sibling found. Both are outside every loop, so the cost is flat
     * whether the trigger set holds one record or two hundred.
     *
     * The query filters on the flags themselves, so a merchant whose other connections are already
     * switched off contributes no rows and no DML. Records in the current trigger set are skipped
     * in memory rather than with an `Id NOT IN :inScopeIds` clause: on insert that set is empty,
     * and an empty bind on NOT IN is a SOQL edge case this guardrail should not depend on. The
     * in-memory skip is exact in both contexts and still costs one query and one update.
     *
     * A failure here is deliberately NOT swallowed: if the previous connection cannot be stood
     * down, the new activation must not be allowed to commit either, or the merchant ends up with
     * two live gateways.
     */
    private static void standDownStoredSiblings(Set<Id> merchantIds, Set<Id> inScopeIds) {
        List<Gateway_Connection__c> flaggedOnMerchant = [
            SELECT Id, Is_Active__c, Is_Default__c
            FROM Gateway_Connection__c
            WHERE Merchant__c IN :merchantIds AND (Is_Active__c = TRUE OR Is_Default__c = TRUE)
        ];

        List<Gateway_Connection__c> staleSiblings = new List<Gateway_Connection__c>();
        for (Gateway_Connection__c sibling : flaggedOnMerchant) {
            if (inScopeIds.contains(sibling.Id)) {
                // Being saved in this very DML - pass 2 already corrected it in memory, and a
                // record cannot be updated from inside its own before trigger.
                continue;
            }
            sibling.Is_Active__c = false;
            sibling.Is_Default__c = false;
            staleSiblings.add(sibling);
        }

        if (staleSiblings.isEmpty()) {
            return;
        }

        cascadeInProgress = true;
        try {
            update staleSiblings;
        } finally {
            cascadeInProgress = false;
        }
    }
}