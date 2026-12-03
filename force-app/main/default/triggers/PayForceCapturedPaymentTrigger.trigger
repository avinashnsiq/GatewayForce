/**
 * PayForceCapturedPaymentTrigger
 * -------------------------------
 * The subscriber for every place a Payment__c becomes Captured. One line, same as
 * PayForceSettlementTrigger - a trigger is a routing decision, and
 * PayForceCapturedPaymentTriggerHandler is where the reasoning lives.
 */
trigger PayForceCapturedPaymentTrigger on Payment__c (after insert, after update) {
    if (Trigger.isInsert) {
        PayForceCapturedPaymentTriggerHandler.afterInsert(Trigger.new);
    } else {
        PayForceCapturedPaymentTriggerHandler.afterUpdate(Trigger.new, Trigger.oldMap);
    }
}
