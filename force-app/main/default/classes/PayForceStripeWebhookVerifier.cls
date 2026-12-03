/**
 * PayForceStripeWebhookVerifier
 * -----------------------------
 * Proves a delivery really is Stripe's, by asking Stripe.
 *
 * The only class in the dynamic webhook that knows the word "Stripe", and the router reaches it by
 * name out of Webhook_Gateway__mdt.Verifier_Class__c - never by importing it. A second gateway is a
 * second class beside this one and a row pointing at it.
 *
 * WHY A CALLBACK AND NOT THE SIGNATURE HEADER
 *   Stripe signs with a webhook secret. This platform keeps secrets in Named Credentials, which by
 *   design will not hand a value back to Apex, so there is no way to compute that HMAC without
 *   first moving the secret somewhere weaker. Asking Stripe what the event says needs no shared
 *   secret and is the stronger position anyway: it survives a leaked signing secret, and a replayed
 *   body resolves to the same immutable event it did the first time.
 *
 *   This is the same reasoning PayForceWebhookResourceGuest already runs on. It is written out again
 *   here rather than referenced because the two are deliberately independent - that endpoint is
 *   live and this one must be able to change without touching it.
 *
 * WHAT IT RETURNS
 *   Stripe's own copy of the event, not the posted body. A forged body naming a real event id is
 *   therefore harmless: what gets routed and recorded is what Stripe says, and the forgery
 *   contributed nothing but the id. A body naming an id Stripe has never heard of is dropped
 *   quietly - answered 2xx, because a 4xx would have Stripe retrying something that will never
 *   resolve.
 */
public without sharing class PayForceStripeWebhookVerifier implements PayForceWebhookVerifier {

    /** Where the event id is in a Stripe delivery. Only used to decide what to go and fetch. */
    private static final String EVENT_ID_PATH = 'id';

    public PayForceWebhookVerification verify(
        Webhook_Gateway__mdt gateway, RestRequest request, String body
    ) {
        String claimedId = PayForceWebhookEvent.asText(
            PayForceWebhookEvent.valueAt(parse(body), EVENT_ID_PATH)
        );
        if (String.isBlank(claimedId)) {
            return PayForceWebhookVerification.reject('The body carries no event id to verify.');
        }

        Gateway_Connection__c connection = stripeConnection();
        if (connection == null) {
            /*
             * Nothing to ask. Refused rather than trusted: an unverifiable delivery and a verified
             * one must never take the same path, and an org with no Stripe connection has no
             * business acting on a body claiming to be from Stripe.
             */
            return PayForceWebhookVerification.reject(
                'No active Stripe gateway connection, so this delivery cannot be verified.'
            );
        }

        HttpRequest fetch = new HttpRequest();
        fetch.setEndpoint('callout:' + connection.Named_Credential_API_Name__c + '/v1/events/' + EncodingUtil.urlEncode(claimedId, 'UTF-8'));
        fetch.setMethod('GET');
        fetch.setTimeout(20000);

        HttpResponse answer;
        try {
            answer = new Http().send(fetch);
        } catch (Exception e) {
            // Could not reach Stripe. Not a refusal of the delivery - a failure of ours - so the
            // gateway is told to try again rather than told the event was rejected.
            return PayForceWebhookVerification.reject('Stripe could not be reached: ' + e.getMessage());
        }

        if (answer.getStatusCode() == 404) {
            return PayForceWebhookVerification.dropQuietly(
                'Stripe does not recognise event ' + claimedId + '. Nothing was acted on.'
            );
        }
        if (answer.getStatusCode() < 200 || answer.getStatusCode() >= 300) {
            return PayForceWebhookVerification.reject(
                'Stripe answered ' + answer.getStatusCode() + ' when asked about event ' + claimedId + '.'
            );
        }

        // Stripe's own copy, which is what everything downstream will see.
        return PayForceWebhookVerification.trust(answer.getBody());
    }

    /**
     * Any active Stripe connection in the org.
     *
     * Deliberately not scoped to a merchant: this endpoint's URL carries the gateway, not the
     * merchant, and the callback only needs credentials good enough to read an event Stripe already
     * published. Which merchant the event belongs to is a question for the handlers, out of the
     * payload.
     */
    private Gateway_Connection__c stripeConnection() {
        List<Gateway_Connection__c> connections = [
            SELECT Named_Credential_API_Name__c
            FROM Gateway_Connection__c
            WHERE Is_Active__c = TRUE AND Named_Credential_API_Name__c != NULL
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        return connections.isEmpty() ? null : connections[0];
    }

    private Object parse(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            return JSON.deserializeUntyped(body);
        } catch (Exception e) {
            return null;
        }
    }
}