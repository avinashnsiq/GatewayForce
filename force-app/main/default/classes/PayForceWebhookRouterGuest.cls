/**
 * PayForceWebhookRouterGuest
 * ---------------------
 * The one endpoint every gateway posts to.
 *
 *   POST /services/apexrest/GatewayForce/gatewayforce/webhook/v2/<gatewayKey>
 *
 * WHAT IS NOT IN THIS CLASS
 *   No gateway name. No event type. No object or field name. No payload shape. Those are the five
 *   things that differ between gateways, so all five are Custom Metadata and this class reads them:
 *   Webhook_Gateway__mdt says how to verify a delivery and where its id, type and subject live;
 *   Webhook_Route__mdt says which handler answers which event; Webhook_Field_Mapping__mdt says
 *   which value lands in which field. Adding Razorpay is three kinds of row and one verifier class.
 *   Nothing here is edited, which is the point - this is the file every gateway's bugs would
 *   otherwise accumulate in.
 *
 * THE ORDER, AND WHY
 *   1. Resolve the gateway from the URL. Unknown or inactive: 404, nothing recorded. An endpoint
 *      that files deliveries for gateways it does not serve is a free disk-filling service.
 *   2. Verify, by the gateway's own strategy. See PayForceWebhookVerifier on why this is a class
 *      name in configuration rather than a branch here.
 *   3. Parse, using the gateway's paths.
 *   4. Record, and stop if this event has already been dealt with. Gateways retry until they get a
 *      2xx and will deliver the same event twice regardless; the ledger is what makes that harmless.
 *      A delivery that FAILED is not "dealt with" and is let through again - see step 4 in the body.
 *   5. Route: every matching route, in order, each in its own try.
 *
 * WHY IT ANSWERS 200 ONCE THE DELIVERY IS REAL
 *   A non-2xx tells the gateway to try again. If our own handler is what broke, the retry breaks
 *   identically - so the failure is written against the delivery for a human and the delivery is
 *   acknowledged. Only an unverifiable, unparseable or unknown request gets a 4xx. This is the same
 *   position PayForceWebhookResourceGuest takes, and for the same reason.
 *
 * EXISTING ENDPOINTS ARE UNTOUCHED
 *   /gatewayforce/webhook/stripe and .../stripe/subscription still exist and still work exactly as
 *   they did. This is a second door, not a replacement: nothing already pointed at them has to move
 *   for a new gateway to be added here.
 */
@RestResource(urlMapping='/gatewayforce/webhook/v2/*')
global without sharing class PayForceWebhookRouterGuest {

    /*
     * without sharing is load bearing: a gateway posts as the site guest user, which owns nothing
     * and can see nothing through sharing. Authorisation is the verifier, not the running user.
     */

    private static final Integer PAYLOAD_MAX = 131072;
    private static final Integer ERROR_MAX = 32768;
    private static final Integer ID_MAX = 255;

    private static final String STATUS_RECEIVED = 'Received';
    private static final String STATUS_PROCESSED = 'Processed';
    private static final String STATUS_FAILED = 'Failed';
    private static final String STATUS_DUPLICATE = 'Duplicate';

    /**
     * Braintree's URL-save challenge. Saving a webhook URL in the Braintree Control Panel first sends a
     * GET with ?bt_challenge=<random>, and only saves the URL if the answer is "<public key>|<HMAC>" made
     * with a key pair Braintree knows. Nothing else in this router answers a GET, and no other gateway
     * asks one, so this serves the braintree gateway only.
     */
    @HttpGet
    global static void challenge() {
        RestRequest request = RestContext.request;
        RestResponse response = RestContext.response;
        response.addHeader('Content-Type', 'text/plain');

        String answer = 'braintree'.equalsIgnoreCase(lastSegmentOf(request)) && request.params != null
            ? PayForceBraintreeWebhookVerifier.challengeResponse(request.params.get('bt_challenge'))
            : null;
        if (answer == null) {
            response.statusCode = 404;
            response.responseBody = Blob.valueOf('Nothing here answers that request.');
            return;
        }
        response.statusCode = 200;
        response.responseBody = Blob.valueOf(answer);
    }

    @HttpPost
    global static void handle() {
        RestRequest request = RestContext.request;
        RestResponse response = RestContext.response;
        response.addHeader('Content-Type', 'application/json');

        String gatewayKey = lastSegmentOf(request);
        String body = (request == null || request.requestBody == null) ? null : request.requestBody.toString();

        // ---------------------------------------------------------------- 1. the gateway
        Webhook_Gateway__mdt gateway = PayForceWebhookConfig.gatewayFor(gatewayKey);
        if (gateway == null) {
            reply(response, 404, 'unknown_gateway', 'No webhook gateway is configured for "' + gatewayKey + '".');
            return;
        }
        if (gateway.Is_Active__c != true) {
            reply(response, 404, 'inactive_gateway', 'The "' + gatewayKey + '" webhook gateway is switched off.');
            return;
        }

        // ---------------------------------------------------------------- 2. is it genuine
        PayForceWebhookVerification verdict;
        try {
            verdict = verifierFor(gateway).verify(gateway, request, body);
        } catch (Exception e) {
            // A verifier that throws is a verifier that has not said yes.
            verdict = PayForceWebhookVerification.reject(
                'The ' + gatewayKey + ' verifier failed: ' + e.getMessage()
            );
        }
        if (verdict == null) {
            verdict = PayForceWebhookVerification.reject('The verifier returned nothing.');
        }
        if (verdict.trusted != true) {
            reply(
                response,
                verdict.acknowledge == true ? 200 : 401,
                'not_verified',
                String.isBlank(verdict.reason) ? 'This delivery could not be verified.' : verdict.reason
            );
            return;
        }

        String trustedBody = String.isBlank(verdict.body) ? body : verdict.body;

        // ---------------------------------------------------------------- 3. what is it
        PayForceWebhookEvent event = PayForceWebhookEvent.parse(gatewayKey, trustedBody, gateway);
        if (event == null) {
            reply(response, 400, 'unreadable_payload', 'The body is not a JSON object.');
            return;
        }

        /*
         * ---------------------------------------------------------------- 4. seen it before?
         *
         * A delivery that was processed is refused. A delivery that FAILED is not: it is let
         * through and its row reused.
         *
         * The distinction is load bearing and was missing at first. A handler failing - a restricted
         * picklist rejecting a gateway's vocabulary, say - left a ledger row behind, and every retry
         * of that event then answered "duplicate" before any handler ran. The payment could never
         * land, and the only way out was deleting the row by hand. "We have seen this id" and "this
         * event has been dealt with" are not the same statement, and only the second is a reason to
         * stop.
         *
         * The row is reused rather than added to, because External_Event_Id__c identifies the
         * delivery: a second row for one event would either be refused by a unique index or leave
         * two rows disagreeing about what happened.
         */
        Webhook_Event__c ledger = ledgerFor(event.eventId);
        if (ledger != null && ledger.Processing_Status__c != STATUS_FAILED) {
            reply(response, 200, 'duplicate', 'Already processed.');
            return;
        }

        if (ledger == null) {
            ledger = new Webhook_Event__c(
                External_Event_Id__c = truncate(event.eventId, ID_MAX),
                Event_Type__c = 'Other',
                Raw_Payload__c = truncate(trustedBody, PAYLOAD_MAX),
                Received_Date__c = System.now(),
                Signature_Valid__c = true,
                Processing_Status__c = STATUS_RECEIVED
            );
            insertLedger(ledger);
        } else {
            // A retry of something that failed. The payload is refreshed too - the verifier just
            // fetched the gateway's current copy, which may differ from the one that failed.
            ledger.Raw_Payload__c = truncate(trustedBody, PAYLOAD_MAX);
            ledger.Received_Date__c = System.now();
            ledger.Processing_Status__c = STATUS_RECEIVED;
            ledger.Processing_Error__c = null;
        }

        // ---------------------------------------------------------------- 5. do the work
        List<Webhook_Route__mdt> routes = PayForceWebhookConfig.routesFor(gatewayKey, event.eventType);
        if (routes.isEmpty()) {
            /*
             * Nothing configured for this event type, which is the normal state of most of them - a
             * gateway sends everything it has and a merchant subscribes to what they need. Recorded
             * as processed rather than failed: there was nothing to do and it was done.
             */
            finish(ledger, STATUS_PROCESSED, 'No route configured for ' + event.eventType + '.');
            reply(response, 200, 'ignored', 'No route configured for ' + event.eventType + '.');
            return;
        }

        List<String> notes = new List<String>();
        List<String> failures = new List<String>();
        for (Webhook_Route__mdt route : routes) {
            try {
                String note = handlerFor(route).handle(event, route);
                notes.add(route.DeveloperName + ': ' + (String.isBlank(note) ? 'done' : note));
            } catch (Exception e) {
                failures.add(route.DeveloperName + ': ' + e.getMessage());
                if (route.Stop_On_Error__c == true) {
                    failures.add('Stopped after ' + route.DeveloperName + '.');
                    break;
                }
            }
        }

        Boolean failed = !failures.isEmpty();
        finish(
            ledger,
            failed ? STATUS_FAILED : STATUS_PROCESSED,
            String.join(failed ? failures : notes, ' | ')
        );

        /*
         * 200 even when a handler failed - see the class header. The gateway retrying would run the
         * same handler against the same payload and fail the same way; the record is where this is
         * dealt with.
         */
        reply(
            response,
            200,
            failed ? 'handled_with_errors' : 'ok',
            String.join(failed ? failures : notes, ' | ')
        );
    }

    // ================================================================================
    // RESOLUTION
    // ================================================================================

    /**
     * The verifier named by the gateway.
     *
     * A missing or unresolvable name is a refusal, never a default: "we could not tell whether this
     * was genuine" and "it is genuine" are not the same answer, and defaulting to trust would make
     * a typo in a configuration row into an open endpoint.
     */
    @TestVisible
    private static PayForceWebhookVerifier verifierFor(Webhook_Gateway__mdt gateway) {
        Object instance = instantiate(gateway.Verifier_Class__c);
        if (instance instanceof PayForceWebhookVerifier) {
            return (PayForceWebhookVerifier) instance;
        }
        throw new WebhookConfigurationException(
            'Verifier_Class__c "' + gateway.Verifier_Class__c + '" is not an accessible class implementing ' +
            'PayForceWebhookVerifier.'
        );
    }

    /**
     * The handler named by the route, or the configuration-only writer when it names none.
     *
     * Defaulting is safe in this direction, unlike the verifier: the default does exactly what the
     * route's own mappings say and nothing else, so an empty Handler_Class__c is a statement rather
     * than an omission.
     */
    @TestVisible
    private static PayForceWebhookHandler handlerFor(Webhook_Route__mdt route) {
        if (String.isBlank(route.Handler_Class__c)) {
            return new PayForceWebhookRecordWriter();
        }
        Object instance = instantiate(route.Handler_Class__c);
        if (instance instanceof PayForceWebhookHandler) {
            return (PayForceWebhookHandler) instance;
        }
        throw new WebhookConfigurationException(
            'Handler_Class__c "' + route.Handler_Class__c + '" is not an accessible class implementing ' +
            'PayForceWebhookHandler.'
        );
    }

    /**
     * Type.forName, with the namespace tried both ways.
     *
     * This package carries a namespace, so a class named in configuration may or may not be written
     * with it, and a merchant's own handler class has no namespace at all. Trying both is the
     * difference between configuration that works and configuration that works if you happen to
     * know which form this org wants.
     */
    private static Object instantiate(String className) {
        if (String.isBlank(className)) {
            return null;
        }
        String name = className.trim();
        Type resolved = Type.forName(name);
        if (resolved == null && !name.contains('.')) {
            String namespace = namespaceOfThisPackage();
            if (String.isNotBlank(namespace)) {
                resolved = Type.forName(namespace, name);
            }
        }
        if (resolved == null) {
            return null;
        }
        try {
            return resolved.newInstance();
        } catch (Exception e) {
            throw new WebhookConfigurationException(
                'Class "' + name + '" could not be constructed - it needs a public no-argument constructor. ' +
                e.getMessage()
            );
        }
    }

    private static String namespaceOfThisPackage() {
        // The namespace this class itself is in, read off its own name rather than hardcoded.
        String self = PayForceWebhookRouterGuest.class.getName();
        return self.contains('.') ? self.substringBefore('.') : null;
    }

    // ================================================================================
    // THE LEDGER
    // ================================================================================

    /**
     * The delivery already on file for this event id, or null.
     *
     * Returns the row rather than a boolean because the caller needs its status: a processed
     * delivery stops here, a failed one is retried through the same row. A blank event id - a
     * gateway that publishes none - always returns null, so those deliveries are never deduped and
     * never blocked by each other.
     */
    private static Webhook_Event__c ledgerFor(String eventId) {
        if (String.isBlank(eventId)) {
            return null;
        }
        try {
            List<Webhook_Event__c> found = [
                SELECT Id, Processing_Status__c, Raw_Payload__c, Received_Date__c, Processing_Error__c
                FROM Webhook_Event__c
                WHERE External_Event_Id__c = :eventId
                ORDER BY CreatedDate DESC
                LIMIT 1
            ];
            return found.isEmpty() ? null : found[0];
        } catch (Exception e) {
            /*
             * A ledger the caller cannot read is not a reason to refuse a genuine delivery.
             *
             * A gateway posts to the public site as its Guest User, and a Guest has no access to
             * Webhook_Event__c at all - the query fails with "sObject type is not supported", which
             * `without sharing` does not lift. That used to escape as an HTTP 500 for every delivery,
             * so the endpoint could never work from the public site. insertLedger and finish already
             * treat an unwritable ledger this way; reading it deserves the same. What this gives up is
             * the router's own dedupe, which a handler that hands off to a platform event replaces with
             * its own - PayForceAuthorizeNetWebhookHandler's Event_Id__c is per transaction and status.
             */
            System.debug(LoggingLevel.WARN, 'PayForceWebhookRouterGuest could not read the ledger: ' + e.getMessage());
            return null;
        }
    }

    /**
     * A ledger that cannot be written is not a reason to refuse a genuine delivery.
     *
     * Losing the audit row is bad; telling the gateway to retry an event the handlers are about to
     * process anyway is worse, because the retry arrives with no ledger row to recognise it by and
     * the work happens twice.
     */
    private static void insertLedger(Webhook_Event__c ledger) {
        try {
            insert ledger;
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'PayForceWebhookRouterGuest could not record the delivery: ' + e.getMessage());
        }
    }

    private static void finish(Webhook_Event__c ledger, String status, String note) {
        if (ledger.Id == null) {
            return;
        }
        try {
            ledger.Processing_Status__c = status;
            ledger.Processing_Error__c = (status == STATUS_FAILED) ? truncate(note, ERROR_MAX) : null;
            update ledger;
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'PayForceWebhookRouterGuest could not close the delivery: ' + e.getMessage());
        }
    }

    // ================================================================================

    /** The URL segment after the resource path - the gateway key. */
    private static String lastSegmentOf(RestRequest request) {
        if (request == null || String.isBlank(request.requestURI)) {
            return null;
        }
        String uri = request.requestURI.removeEnd('/');
        return uri.substringAfterLast('/');
    }

    private static void reply(RestResponse response, Integer status, String code, String message) {
        response.statusCode = status;
        response.responseBody = Blob.valueOf(JSON.serialize(new Map<String, Object>{
            'status' => code,
            'message' => message
        }));
    }

    private static String truncate(String value, Integer max) {
        if (String.isBlank(value)) {
            return value;
        }
        return value.length() <= max ? value : value.substring(0, max);
    }

    public class WebhookConfigurationException extends Exception {
    }
}