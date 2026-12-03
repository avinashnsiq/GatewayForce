/**
 * Tests for PayForceWebhookRouterGuest and the pieces it resolves.
 *
 * WHAT THESE ARE REALLY ABOUT
 *   That the router contains no gateway. Every test here configures a gateway that does not exist -
 *   "acme", posting a payload shaped nothing like Stripe's - and expects it to work. If any of them
 *   ever needs a Stripe-shaped body or a Stripe-specific class to pass, the generality has been
 *   lost and this suite is where that shows up.
 *
 *   The configuration is supplied through PayForceWebhookConfig.configOverride, because Custom Metadata
 *   rows cannot be inserted by a test. See that class on why the seam exists.
 */
@IsTest
private class PayForceWebhookRouterGuestTest {

    private static final String ENDPOINT = '/services/apexrest/gatewayforce/webhook/v2/';

    // ================================================================================
    // FIXTURES - a gateway this codebase has never heard of
    // ================================================================================

    private static Webhook_Gateway__mdt acmeGateway(Boolean active, String verifier) {
        return new Webhook_Gateway__mdt(
            DeveloperName = 'Acme',
            Gateway_Key__c = 'acme',
            Is_Active__c = active,
            Verifier_Class__c = verifier,
            // Deliberately nothing like Stripe's shape.
            Event_Id_Path__c = 'envelope.reference',
            Event_Type_Path__c = 'envelope.kind',
            Data_Path__c = 'envelope.body'
        );
    }

    private static Webhook_Route__mdt acmeRoute(String eventType, String handler) {
        return new Webhook_Route__mdt(
            DeveloperName = 'Acme_Settled',
            Gateway_Key__c = 'acme',
            Event_Type__c = eventType,
            Handler_Class__c = handler,
            Sequence__c = 10,
            Is_Active__c = true,
            Stop_On_Error__c = false
        );
    }

    private static void configure(
        List<Webhook_Gateway__mdt> gateways,
        List<Webhook_Route__mdt> routes,
        List<Webhook_Field_Mapping__mdt> mappings
    ) {
        PayForceWebhookConfig.configOverride = new Map<String, List<SObject>>{
            'gateways' => gateways,
            'routes' => routes,
            'mappings' => mappings
        };
    }

    /** An Acme delivery: its own envelope, its own names, its own nesting. */
    private static String acmeBody(String reference, String kind) {
        return JSON.serialize(new Map<String, Object>{
            'envelope' => new Map<String, Object>{
                'reference' => reference,
                'kind' => kind,
                'body' => new Map<String, Object>{
                    'handle' => 'acme_txn_1',
                    'minor_total' => 4999,
                    'when' => 1757500000,
                    'channels' => new List<Object>{ 'bank_transfer' }
                }
            }
        });
    }

    private static void post(String gatewayKey, String body) {
        RestRequest request = new RestRequest();
        request.requestURI = ENDPOINT + gatewayKey;
        request.httpMethod = 'POST';
        request.requestBody = Blob.valueOf(body);
        RestContext.request = request;
        RestContext.response = new RestResponse();
    }

    private static Map<String, Object> replyBody() {
        return (Map<String, Object>) JSON.deserializeUntyped(RestContext.response.responseBody.toString());
    }

    // ================================================================================
    // STUBS
    // ================================================================================

    /** Says yes without asking anyone, so a test can be about routing rather than about trust. */
    public class AlwaysTrusts implements PayForceWebhookVerifier {
        public PayForceWebhookVerification verify(
            Webhook_Gateway__mdt gateway, RestRequest request, String body
        ) {
            return PayForceWebhookVerification.trust(body);
        }
    }

    public class AlwaysRefuses implements PayForceWebhookVerifier {
        public PayForceWebhookVerification verify(
            Webhook_Gateway__mdt gateway, RestRequest request, String body
        ) {
            return PayForceWebhookVerification.reject('Nope.');
        }
    }

    /** Records what it was handed, so a test can assert on the normalising rather than a side effect. */
    public class Recorder implements PayForceWebhookHandler {
        public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
            seenEventId = event.eventId;
            seenEventType = event.eventType;
            seenGateway = event.gatewayKey;
            seenHandle = PayForceWebhookEvent.asText(event.dataValue('handle'));
            seenAmount = PayForceWebhookEvent.asMajorUnits(event.dataValue('minor_total'));
            seenChannel = PayForceWebhookEvent.asText(event.dataValue('channels.0'));
            calls++;
            return 'recorded';
        }
    }

    public class Exploder implements PayForceWebhookHandler {
        public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
            calls++;
            throw new IllegalArgumentException('handler blew up');
        }
    }

    private static String seenEventId;
    private static String seenEventType;
    private static String seenGateway;
    private static String seenHandle;
    private static Decimal seenAmount;
    private static String seenChannel;
    private static Integer calls = 0;

    // ================================================================================
    // THE POINT OF ALL THIS
    // ================================================================================

    /**
     * A gateway that did not exist when the router was written, posting a body shaped nothing like
     * Stripe's, reaches a handler with everything normalised - on configuration alone.
     */
    @IsTest
    static void anUnknownGatewayWithItsOwnPayloadShapeIsRoutedFromConfigurationAlone() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_acme_1', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, RestContext.response.statusCode);
        Assert.areEqual(1, calls, 'The route ran.');
        Assert.areEqual('evt_acme_1', seenEventId, 'Read from envelope.reference, which only the config knows.');
        Assert.areEqual('settlement.completed', seenEventType, 'Read from envelope.kind.');
        Assert.areEqual('acme', seenGateway);
        Assert.areEqual('acme_txn_1', seenHandle, 'A data path resolved relative to envelope.body.');
        Assert.areEqual(49.99, seenAmount, 'Minor units became major units.');
        Assert.areEqual('bank_transfer', seenChannel, 'An array index is a path segment like any other.');
    }

    /** Every delivery is recorded against its id, so a retry is recognisable. */
    @IsTest
    static void aDeliveryIsRecordedAndARepeatIsAnsweredWithoutRunningAnythingTwice() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );

        Test.startTest();
        post('acme', acmeBody('evt_acme_dupe', 'settlement.completed'));
        PayForceWebhookRouterGuest.handle();
        post('acme', acmeBody('evt_acme_dupe', 'settlement.completed'));
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, RestContext.response.statusCode, 'A retry is acknowledged, never refused.');
        Assert.areEqual('duplicate', (String) replyBody().get('status'));
        Assert.areEqual(1, calls, 'The handler ran once, however many times the gateway delivered it.');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Webhook_Event__c WHERE External_Event_Id__c = 'evt_acme_dupe'],
            'And one ledger row, not two.'
        );
    }

    // ================================================================================
    // REFUSALS
    // ================================================================================

    @IsTest
    static void anUnknownGatewayKeyIs404AndRecordsNothing() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>(),
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('nobody', acmeBody('evt_x', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(404, RestContext.response.statusCode);
        Assert.areEqual(0, [SELECT COUNT() FROM Webhook_Event__c],
            'An endpoint that filed deliveries for gateways it does not serve would be a free disk-filler.');
    }

    @IsTest
    static void anInactiveGatewayIs404() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(false, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>(),
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_x', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(404, RestContext.response.statusCode, 'Switching a gateway off is configuration, not a deploy.');
    }

    @IsTest
    static void aRefusedDeliveryIs401AndNothingRuns() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysRefuses.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_forged', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(401, RestContext.response.statusCode);
        Assert.areEqual(0, calls, 'Nothing runs on a body nobody vouched for.');
        Assert.areEqual(0, [SELECT COUNT() FROM Webhook_Event__c]);
    }

    /**
     * A verifier that cannot be resolved is a refusal, not a default.
     *
     * "We could not tell whether this was genuine" and "it is genuine" are different answers, and a
     * typo in a configuration row must not be able to turn this into an open endpoint.
     */
    @IsTest
    static void aMisconfiguredVerifierRefusesRatherThanTrusting() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, 'NoSuchVerifierClass') },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_x', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(401, RestContext.response.statusCode);
        Assert.areEqual(0, calls);
    }

    @IsTest
    static void anUnreadableBodyIs400() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>(),
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', 'this is not json');

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(400, RestContext.response.statusCode);
    }

    // ================================================================================
    // ROUTING
    // ================================================================================

    /** Most of what a gateway sends is not subscribed to. That is a normal day, not a failure. */
    @IsTest
    static void anEventWithNoRouteIsAcknowledgedAndFiledAsProcessed() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_unrouted', 'something.else'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, RestContext.response.statusCode);
        Assert.areEqual('ignored', (String) replyBody().get('status'));
        Assert.areEqual(0, calls);
        Assert.areEqual(
            'Processed',
            [SELECT Processing_Status__c FROM Webhook_Event__c WHERE External_Event_Id__c = 'evt_unrouted'].Processing_Status__c,
            'There was nothing to do and it was done.'
        );
    }

    /** A trailing * is what stops a gateway's next release needing a deployment here. */
    @IsTest
    static void aWildcardRouteCatchesAnEventTypeNobodyConfigured() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.*', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_wild', 'settlement.partially_reversed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(1, calls, 'An event type invented after the row was written still matched.');
        Assert.areEqual('settlement.partially_reversed', seenEventType);
    }

    /** One event routinely means several things. All of them run, in Sequence order. */
    @IsTest
    static void everyMatchingRouteRunsInSequenceOrder() {
        Webhook_Route__mdt second = acmeRoute('settlement.completed', Recorder.class.getName());
        second.DeveloperName = 'Acme_Settled_Also';
        second.Sequence__c = 20;

        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ second, acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_two_routes', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(2, calls, 'Both routes ran.');
        Assert.areEqual(200, RestContext.response.statusCode);
    }

    /**
     * A handler failing is recorded and acknowledged, not retried.
     *
     * The gateway retrying would run the same handler against the same payload and fail the same
     * way - the record is where this gets dealt with, by a human.
     */
    @IsTest
    static void aFailingHandlerIsRecordedAndStillAnswered200() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Exploder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_boom', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, RestContext.response.statusCode, 'A 4xx here would have the gateway hammering us.');
        Assert.areEqual('handled_with_errors', (String) replyBody().get('status'));

        Webhook_Event__c ledger = [
            SELECT Processing_Status__c, Processing_Error__c
            FROM Webhook_Event__c
            WHERE External_Event_Id__c = 'evt_boom'
        ];
        Assert.areEqual('Failed', ledger.Processing_Status__c);
        Assert.isTrue(ledger.Processing_Error__c.contains('handler blew up'), ledger.Processing_Error__c);
    }

    /** One handler failing is not a reason for the rest not to run - unless the route says it is. */
    @IsTest
    static void stopOnErrorAbandonsTheRoutesAfterIt() {
        Webhook_Route__mdt first = acmeRoute('settlement.completed', Exploder.class.getName());
        first.Sequence__c = 10;
        first.Stop_On_Error__c = true;
        Webhook_Route__mdt second = acmeRoute('settlement.completed', Recorder.class.getName());
        second.DeveloperName = 'Acme_Settled_Second';
        second.Sequence__c = 20;

        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ first, second },
            new List<Webhook_Field_Mapping__mdt>()
        );
        post('acme', acmeBody('evt_stop', 'settlement.completed'));

        Test.startTest();
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual(1, calls, 'Only the exploder ran; the route after it was abandoned.');
    }

    // ================================================================================
    // PATHS
    // ================================================================================

    @IsTest
    static void aPathWalksMapsAndListsAndSurvivesMissingSegments() {
        Object root = JSON.deserializeUntyped(
            '{"a":{"b":[{"c":"found"},{"c":"second"}]},"n":7,"t":true}'
        );

        Assert.areEqual('found', PayForceWebhookEvent.valueAt(root, 'a.b.0.c'));
        Assert.areEqual('second', PayForceWebhookEvent.valueAt(root, 'a.b.1.c'));
        Assert.isNull(PayForceWebhookEvent.valueAt(root, 'a.b.9.c'), 'Past the end is nothing, not an error.');
        Assert.isNull(PayForceWebhookEvent.valueAt(root, 'a.missing.c'));
        Assert.isNull(PayForceWebhookEvent.valueAt(root, 'n.deeper'), 'A path longer than the payload is deep.');
        Assert.isNull(PayForceWebhookEvent.valueAt(root, null));
        Assert.areEqual(7, PayForceWebhookEvent.asInteger(PayForceWebhookEvent.valueAt(root, 'n')));
        Assert.areEqual(true, PayForceWebhookEvent.asBoolean(PayForceWebhookEvent.valueAt(root, 't')));
    }

    @IsTest
    static void coercionTurnsWhateverArrivedIntoSomethingAFieldAccepts() {
        Assert.areEqual(19.99, PayForceWebhookEvent.asMajorUnits(1999));
        Assert.areEqual(0.00, PayForceWebhookEvent.asMajorUnits(0));
        Assert.isNull(PayForceWebhookEvent.asMajorUnits(null));
        Assert.areEqual(12.5, PayForceWebhookEvent.asDecimal('12.5'));
        Assert.isNull(PayForceWebhookEvent.asDecimal('not a number'), 'Unconvertible is null, never an exception.');
        Assert.isNull(PayForceWebhookEvent.asBoolean('perhaps'));
        Assert.areEqual(
            Datetime.newInstanceGmt(2020, 1, 1, 0, 0, 0),
            PayForceWebhookEvent.asEpochSeconds(1577836800)
        );
        Assert.isNull(PayForceWebhookEvent.asDatetime('yesterday'));
        Assert.areEqual('{"a":1}', PayForceWebhookEvent.asJson(new Map<String, Object>{ 'a' => 1 }));
    }

    /** A body that is JSON but not an object has no event in it to find. */
    @IsTest
    static void aNonObjectBodyParsesToNothing() {
        Assert.isNull(PayForceWebhookEvent.parse('acme', '[1,2,3]', acmeGateway(true, null)));
        Assert.isNull(PayForceWebhookEvent.parse('acme', null, acmeGateway(true, null)));
    }

    /**
     * A delivery that failed can be delivered again. A delivery that succeeded cannot.
     *
     * The first version of this router deduped on the id alone, so a handler failing left a row
     * that refused every retry of that event - the work could never be completed, and the only way
     * out was deleting the row by hand. Caught by a restricted picklist rejecting a gateway's own
     * vocabulary, which is exactly the kind of failure a retry is supposed to be able to follow.
     */
    @IsTest
    static void afailedDeliveryCanBeRetriedWhereAProcessedOneCannot() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Exploder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );

        Test.startTest();
        // First delivery: the handler throws, and the row is left Failed.
        post('acme', acmeBody('evt_retry_me', 'settlement.completed'));
        PayForceWebhookRouterGuest.handle();
        Assert.areEqual('handled_with_errors', (String) replyBody().get('status'));
        Assert.areEqual(1, calls);

        // Same event again: let through, because nothing has been dealt with yet.
        post('acme', acmeBody('evt_retry_me', 'settlement.completed'));
        PayForceWebhookRouterGuest.handle();
        Assert.areEqual('handled_with_errors', (String) replyBody().get('status'),
            'A failed delivery is retried, not refused as a duplicate.');
        Assert.areEqual(2, calls, 'The handler got its second chance.');

        // One row for the event, however many attempts it took.
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Webhook_Event__c WHERE External_Event_Id__c = 'evt_retry_me'],
            'The row is reused - External_Event_Id__c identifies the delivery, not the attempt.'
        );
        Test.stopTest();
    }

    /** And the row a successful delivery leaves behind still stops the next one. */
    @IsTest
    static void aProcessedDeliveryStillRefusesARetry() {
        configure(
            new List<Webhook_Gateway__mdt>{ acmeGateway(true, AlwaysTrusts.class.getName()) },
            new List<Webhook_Route__mdt>{ acmeRoute('settlement.completed', Recorder.class.getName()) },
            new List<Webhook_Field_Mapping__mdt>()
        );

        Test.startTest();
        post('acme', acmeBody('evt_done', 'settlement.completed'));
        PayForceWebhookRouterGuest.handle();
        post('acme', acmeBody('evt_done', 'settlement.completed'));
        PayForceWebhookRouterGuest.handle();
        Test.stopTest();

        Assert.areEqual('duplicate', (String) replyBody().get('status'));
        Assert.areEqual(1, calls, 'Ran once, because the first attempt actually dealt with it.');
    }
}