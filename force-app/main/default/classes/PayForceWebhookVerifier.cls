/**
 * How one gateway proves a delivery is really from it.
 *
 * WHY THIS IS A STRATEGY AND NOT A SHARED HMAC CHECK
 *   Gateways do not agree on what proof looks like, and one of them - the one already live here -
 *   cannot be checked the obvious way at all. Stripe signs with a webhook secret, and this platform
 *   keeps secrets in Named Credentials, which by design will not hand a value back to Apex. There
 *   is no way to compute that HMAC without first weakening where the secret lives, so
 *   PayForceStripeWebhookVerifier asks Stripe what the event says instead and trusts the answer,
 *   not the body. Another gateway may well sign with a secret that is legitimately readable, and
 *   should be checked that way.
 *
 *   Writing that as a branch inside the router would make the router the place every gateway's
 *   security lands. Here, each gateway names its own class and the router only asks the question.
 *
 * A VERIFIER MAY REPLACE THE BODY
 *   verify() returns the payload to act on, not just a verdict. A callback verifier has fetched the
 *   authoritative version of the event from the gateway itself, and that - rather than the posted
 *   rumour - is what should be routed and recorded. A signature verifier returns the body it was
 *   given, because checking the signature is precisely a statement that those bytes are genuine.
 */
public interface PayForceWebhookVerifier {
    /**
     * @param gateway the configuration row for this gateway
     * @param request the raw inbound request, for headers and URL - never trusted, only read
     * @param body    exactly the bytes posted
     * @return the verdict, and the payload to act on. Never null.
     */
    PayForceWebhookVerification verify(Webhook_Gateway__mdt gateway, RestRequest request, String body);
}
