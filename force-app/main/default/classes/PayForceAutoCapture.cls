/**
 * PayForceAutoCapture
 * ===================
 * Takes the money the checkout has just authorised, so nobody has to press Capture - and steps
 * aside cleanly when it cannot, so somebody still can.
 *
 * WHY THE GATEWAY IS STILL TOLD capture_method=manual
 *   Because "automatic, with manual as the fallback" is only possible that way round. Had Stripe
 *   been told to capture automatically, a payment that could not be captured would simply have
 *   failed: there is no state in which Stripe holds the card and waits. Authorising first and
 *   capturing a moment later gives exactly that state. When this capture fails - a timeout, a
 *   Stripe error, a callout limit - the authorisation is untouched, the payment is recorded as
 *   Authorized, and the Capture button on the transaction console does what this could not.
 *
 * WHAT IT CHANGES
 *   Only the AuthResult it is handed. A capture that worked rewrites responseCode to succeeded,
 *   which is what persistOutcome reads to record Captured / Auto. One that did not leaves the
 *   result as the successful authorisation it was and says why in autoCaptureError, which
 *   persistOutcome writes onto the payment for the operator who will capture it by hand.
 *
 * NOTHING IN HERE MAY THROW
 *   The card is already authorised when this runs. A failure to capture must never become a
 *   failure to record the payment.
 */
public without sharing class PayForceAutoCapture {

    /** What Stripe reports once the money has actually been taken. */
    public static final String STATUS_SUCCEEDED = 'succeeded';

    /**
     * What Stripe reports when a capture was accepted but the method settles asynchronously - ACH's
     * ordinary answer. Not a failure: Stripe has started moving the money, it just has not cleared
     * yet (normally a few business days for a bank debit). PayForceStripeAdapter.HEALTHY_STATUSES
     * already treats processing as healthy everywhere else in this app; this class had not caught up.
     */
    private static final String STATUS_PROCESSING = 'processing';

    /**
     * What a successful authorisation that is only HOLDING the money looks like: requires_capture on
     * a PaymentIntent, unpaid on a hosted Checkout Session that nonetheless has an intent.
     */
    private static final Set<String> HELD = new Set<String>{ 'requires_capture', 'unpaid' };

    /** Authorize.Net's own held-and-approved answer to authOnlyTransaction - see PayForceGatewayService. */
    private static final String AUTHORIZE_NET_APPROVED = '1';
    /** What Authorize.Net reports once priorAuthCaptureTransaction has actually taken the money. */
    private static final String AUTHORIZE_NET_CAPTURED = '1';

    /**
     * Must be called before the transaction's first DML: it makes a callout.
     */
    public static void attempt(Gateway_Connection__c gateway, PayForceGatewayService.AuthResult result) {
        if (result == null || result.success != true || gateway == null) {
            return;
        }
        if (PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
            attemptStripe(gateway, result);
            return;
        }
        if (PayForceGatewayService.AUTHORIZE_NET_GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
            attemptAuthorizeNet(gateway, result);
            return;
        }
        if (PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c)) {
            attemptBraintree(gateway, result);
        }
        // Any other gateway: declined, already settled, or a dialect this class does not speak yet.
    }

    /**
     * As attemptAuthorizeNet, for Braintree's authorizePaymentMethod / captureTransaction pair: a held card
     * answers AUTHORIZED, and captureTransaction moves it to SUBMITTED_FOR_SETTLEMENT, which is Braintree's
     * word for "taken". Anything else (a bank debit is already SETTLEMENT_PENDING and is never routed here)
     * is left exactly as it came.
     */
    private static void attemptBraintree(Gateway_Connection__c gateway, PayForceGatewayService.AuthResult result) {
        if (!PayForceBraintreeAdapter.STATUS_AUTHORIZED.equals(result.responseCode) || String.isBlank(result.transactionToken)) {
            return;
        }

        try {
            PayForceGatewayService.AuthResult capture = PayForceBraintreeAdapter.capture(gateway, result.transactionToken);
            if (capture != null && capture.success == true) {
                result.responseCode = STATUS_SUCCEEDED;
                return;
            }
            recordFailure(result, capture);
        } catch (Exception e) {
            recordException(result, e);
        }
    }

    private static void attemptStripe(Gateway_Connection__c gateway, PayForceGatewayService.AuthResult result) {
        if (!HELD.contains(result.responseCode)) {
            return;
        }
        if (String.isBlank(gateway.Named_Credential_API_Name__c) || String.isBlank(result.transactionToken)) {
            return;
        }

        try {
            PayForceGatewayService.AuthResult capture = PayForceStripeAdapter.captureHeld(
                gateway.Named_Credential_API_Name__c, result.transactionToken
            );
            /*
             * succeeded and nothing else. The adapter counts requires_capture and processing as
             * healthy, which is right for an authorisation and wrong here: neither means the money
             * has been taken, and recording Captured on either would be a lie.
             */
            if (capture != null && capture.success == true && STATUS_SUCCEEDED.equals(capture.responseCode)) {
                result.responseCode = STATUS_SUCCEEDED;
                return;
            }
            /*
             * A capture Stripe accepted but has not finished settling. Recording it as
             * autoCaptureError would tell an operator to capture this by hand - there is nothing
             * left for the Capture button to do, and asking Stripe to capture an already-capturing
             * intent again would just be refused. The payment_intent.succeeded webhook
             * (Stripe_Payment_Captured route) is what finalises this to Captured once the debit
             * actually clears; until then the payment stays Authorized, which is the honest answer
             * to "has an operator's manual capture already happened" - see the header on Capture_Type.
             */
            if (capture != null && capture.success == true && STATUS_PROCESSING.equals(capture.responseCode)) {
                result.responseCode = STATUS_PROCESSING;
                return;
            }
            recordFailure(result, capture);
        } catch (Exception e) {
            recordException(result, e);
        }
    }

    /**
     * As attemptStripe, for Authorize.Net's own two-call shape: authOnlyTransaction leaves
     * result.responseCode at "1" (Approved/held), and captureAuthorizeNetHeld's priorAuthCaptureTransaction
     * answers "1" again on an actual capture - Authorize.Net reuses the same code for both, unlike
     * Stripe's distinct per-state strings, so responseCode here means "captured", not "held", once
     * this method returns successfully.
     */
    private static void attemptAuthorizeNet(Gateway_Connection__c gateway, PayForceGatewayService.AuthResult result) {
        if (!AUTHORIZE_NET_APPROVED.equals(result.responseCode) || String.isBlank(result.transactionToken)) {
            return;
        }

        try {
            PayForceGatewayService.AuthResult capture =
                PayForceGatewayService.captureAuthorizeNetHeld(gateway, result.transactionToken);
            if (capture != null && capture.success == true && AUTHORIZE_NET_CAPTURED.equals(capture.responseCode)) {
                result.responseCode = STATUS_SUCCEEDED;
                return;
            }
            recordFailure(result, capture);
        } catch (Exception e) {
            recordException(result, e);
        }
    }

    private static void recordFailure(PayForceGatewayService.AuthResult result, PayForceGatewayService.AuthResult capture) {
        String code = (capture == null) ? null : capture.responseCode;
        String message = (capture == null) ? null : capture.errorMessage;
        result.autoCaptureError = 'Automatic capture failed' +
            (String.isBlank(code) ? '' : ' (' + code + ')') +
            (String.isBlank(message) ? '.' : ': ' + message);
        logFailure(result);
    }

    private static void recordException(PayForceGatewayService.AuthResult result, Exception e) {
        result.autoCaptureError = 'Automatic capture failed: ' + e.getTypeName() + ' - ' + e.getMessage();
        logFailure(result);
    }

    private static void logFailure(PayForceGatewayService.AuthResult result) {
        System.debug(LoggingLevel.ERROR,
            'PayForceAutoCapture: ' + result.transactionToken + ' stays Authorized - ' + result.autoCaptureError);
    }
}
