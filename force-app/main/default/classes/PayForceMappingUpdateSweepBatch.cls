/**
 * PayForceMappingUpdateSweepBatch
 * =================================
 * The guaranteed backstop for the mapped-amount-decrement-on-capture feature and its refund-reversal
 * counterpart - see PayForceMappingUpdateHandler's own header for why one is needed at all: real
 * platform event delivery for a trigger-published PayForce_Mapping_Update__e proved unreliable in
 * this org, and a Community/Guest checkout can never read Payment_Object_Mapping__c itself to do the
 * work inline.
 *
 * Runs as whichever admin scheduled it (see PayForceMappingUpdateSweepScheduler), so every
 * Payment_Object_Mapping__c read and every mapped-record write happens in a context that can
 * actually see both - never Guest, never a Community licence.
 *
 * TWO QUERIES IN start() RATHER THAN A SECOND BATCH CLASS
 *   Captures and refunds are found independently and unioned into one scope. The refund half is
 *   filtered in Apex, not SOQL - a WHERE clause cannot compare Total_Refunded__c to
 *   Mapping_Refund_Applied__c directly, since SOQL has no field-to-field comparison, only
 *   field-to-literal/bind-variable.
 *
 * NO SCOPE=1 NEEDED, UNLIKE PayForceEmiAutoChargeBatch
 *   That batch makes a callout per record and must keep each execute() to its own transaction. This
 *   one only runs SOQL and DML - Database.Batchable's default scope of 200 is fine.
 */
public without sharing class PayForceMappingUpdateSweepBatch implements Database.Batchable<SObject> {

    public Database.QueryLocator start(Database.BatchableContext context) {
        Set<Id> ids = new Set<Id>();
        for (Payment__c payment : [
            SELECT Id
            FROM Payment__c
            WHERE Status__c = 'Captured' AND Related_Record_Id__c != null AND Mapping_Applied__c = false
        ]) {
            ids.add(payment.Id);
        }
        for (Payment__c payment : [
            SELECT Id, Total_Refunded__c, Mapping_Refund_Applied__c
            FROM Payment__c
            WHERE Related_Record_Id__c != null AND Total_Refunded__c > 0
        ]) {
            Decimal alreadyApplied = payment.Mapping_Refund_Applied__c == null ? 0 : payment.Mapping_Refund_Applied__c;
            if (payment.Total_Refunded__c > alreadyApplied) {
                ids.add(payment.Id);
            }
        }
        return Database.getQueryLocator([SELECT Id FROM Payment__c WHERE Id IN :ids]);
    }

    public void execute(Database.BatchableContext context, List<Payment__c> scope) {
        Set<Id> paymentIds = new Set<Id>();
        for (Payment__c payment : scope) {
            paymentIds.add(payment.Id);
        }
        PayForceMappingUpdateHandler.applyNow(paymentIds);
        PayForceMappingUpdateHandler.applyRefundsNow(paymentIds);
    }

    public void finish(Database.BatchableContext context) {
        // Nothing left to summarise - Mapping_Applied__c/Mapping_Refund_Applied__c on each
        // Payment__c is the audit trail.
    }
}
