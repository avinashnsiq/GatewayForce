/**
 * What a webhook route does with an event.
 *
 * The extension point that keeps PayForceWebhookRouterGuest finished. A new kind of work is a class
 * implementing this and a Webhook_Route__mdt row naming it; the router resolves it by name and
 * never learns what it does. Most routes need no implementation at all - PayForceWebhookRecordWriter
 * covers "put these values on that object" entirely from configuration.
 *
 * CONTRACT
 *   handle() runs after the delivery has been verified, deduped and recorded, inside the same
 *   transaction as every other route matching the same event. It may do DML. It must not do
 *   callouts if any route before it has: the platform forbids it, and the router cannot know what
 *   order a merchant will put routes in. A handler that needs a callout should enqueue one.
 *
 *   Throwing is a legitimate way to fail. The router catches, records the message against the
 *   delivery, and either stops or carries on according to the route's Stop_On_Error__c - so a
 *   handler does not need to know whether it is the only one running.
 */
public interface PayForceWebhookHandler {
    /**
     * @param event the delivery, already normalised - see PayForceWebhookEvent
     * @param route the row that selected this handler, carrying its own configuration
     * @return a short line for the delivery record saying what happened, or null for nothing worth
     *         saying. Not a success flag: failure is an exception, because a handler that returns
     *         "failed" and a handler that throws would otherwise need two error paths.
     */
    String handle(PayForceWebhookEvent event, Webhook_Route__mdt route);
}