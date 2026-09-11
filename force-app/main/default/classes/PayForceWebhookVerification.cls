/**
 * A verifier's verdict, and the payload it vouches for.
 *
 * Carries the body rather than only a boolean because a callback verifier has just fetched the
 * authoritative version of the event from the gateway - that is what should be routed and recorded,
 * not the unverified thing that arrived. See PayForceWebhookVerifier.
 */
public class PayForceWebhookVerification {

    /** Whether to act on this delivery at all. */
    public Boolean trusted { get; private set; }

    /** Why not, in words a human reading the delivery record can act on. Null when trusted. */
    public String reason { get; private set; }

    /**
     * The payload to route. The posted body for a signature check; the gateway's own answer for a
     * callback check. Null falls back to what was posted.
     */
    public String body { get; private set; }

    /**
     * Whether an untrusted delivery should be answered 2xx.
     *
     * A forged body deserves a 401 - it is not a delivery, and the sender should hear so. A body
     * that is genuine but names an event the gateway has since forgotten is different: refusing it
     * makes the gateway retry forever. The verifier is the only thing that can tell those apart.
     */
    public Boolean acknowledge { get; private set; }

    private PayForceWebhookVerification() {
    }

    public static PayForceWebhookVerification trust(String body) {
        PayForceWebhookVerification out = new PayForceWebhookVerification();
        out.trusted = true;
        out.body = body;
        out.acknowledge = true;
        return out;
    }

    /** Refused, and the sender is told so - nothing here looked genuine. */
    public static PayForceWebhookVerification reject(String reason) {
        PayForceWebhookVerification out = new PayForceWebhookVerification();
        out.trusted = false;
        out.reason = reason;
        out.acknowledge = false;
        return out;
    }

    /** Refused, but answered 2xx: retrying it would not help either of us. */
    public static PayForceWebhookVerification dropQuietly(String reason) {
        PayForceWebhookVerification out = new PayForceWebhookVerification();
        out.trusted = false;
        out.reason = reason;
        out.acknowledge = true;
        return out;
    }
}
