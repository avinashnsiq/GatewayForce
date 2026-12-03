/**
 * PayForceSettlementTrigger
 * -------------------------
 * The subscriber for PayForce_Settlement__e. One line, because a trigger is a routing decision and
 * PayForceSettlementHandler is where the reasoning lives.
 *
 * This runs as the Automated Process user rather than as whoever paid, which is the whole point:
 * a Guest User can never be granted Edit on Payment_Link__c or Payment_Request__c - the user
 * license refuses it - so the checkout publishes an event and the work happens over here instead.
 */
trigger PayForceSettlementTrigger on PayForce_Settlement__e (after insert) {
    PayForceSettlementHandler.handle(Trigger.new);
}