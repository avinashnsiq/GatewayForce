/**
 * PayForceWebhookEventTrigger
 * ---------------------------
 * The subscriber for PayForce_Webhook__e. One line, because a trigger is a routing decision and
 * PayForceWebhookEventHandler is where the reasoning lives.
 *
 * This runs as the Automated Process user rather than as the site Guest User the gateway posts as,
 * which is the whole point: a guest can neither see Webhook_Event__c nor edit a Payment__c.
 */
trigger PayForceWebhookEventTrigger on PayForce_Webhook__e (after insert) {
    PayForceWebhookEventHandler.handle(Trigger.new);
}
