/**
 * GatewayConnectionTrigger
 * ------------------------
 * The only trigger on Gateway_Connection__c. It carries no logic of its own - every rule lives in
 * GatewayConnectionTriggerHandler so the guardrail stays unit testable and callable from anywhere.
 *
 * before insert / before update only. The single-active-gateway rules all either mutate the record
 * in flight (Is_Active__c, Is_Default__c) or reject it with addError, and both of those are only
 * free of a second DML pass in a before context.
 */
trigger GatewayConnectionTrigger on Gateway_Connection__c (before insert, before update) {
    if (Trigger.isBefore) {
        if (Trigger.isInsert) {
            GatewayConnectionTriggerHandler.handleBeforeInsert(Trigger.new);
        } else if (Trigger.isUpdate) {
            GatewayConnectionTriggerHandler.handleBeforeUpdate(Trigger.new, Trigger.oldMap);
        }
    }
}