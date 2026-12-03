/**
 * PayForceRecurringWebhookTrigger
 * --------------------------------
 * The subscriber for PayForce_Recurring_Webhook__e. One line, because a trigger is a routing decision
 * and PayForceRecurringWebhookEventHandler is where the reasoning lives.
 *
 * This runs as the Automated Process user rather than as the site Guest User that published the
 * event, which is the whole point - see PayForceRecurringWebhookEventHandler's own header on why the
 * guest cannot do this work itself.
 */
trigger PayForceRecurringWebhookTrigger on PayForce_Recurring_Webhook__e (after insert) {
    PayForceRecurringWebhookEventHandler.handle(Trigger.new);
}
