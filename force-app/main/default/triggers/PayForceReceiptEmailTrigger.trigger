/**
 * PayForceReceiptEmailTrigger
 * ----------------------------
 * The subscriber for PayForce_Receipt_Email__e. One line, same as PayForceSettlementTrigger and
 * PayForceRecurringWebhookTrigger - a trigger is a routing decision, and PayForceReceiptEmailHandler
 * is where the reasoning lives.
 *
 * This runs as the Automated Process user regardless of which user published the event, which is the
 * whole point - see PayForceReceiptEmailHandler's own header on why a Guest-originated capture needs
 * that.
 */
trigger PayForceReceiptEmailTrigger on PayForce_Receipt_Email__e (after insert) {
    PayForceReceiptEmailHandler.handle(Trigger.new);
}
