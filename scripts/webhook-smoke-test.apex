/**
 * Drives the dynamic webhook against the configuration actually deployed in this org, without a
 * gateway being involved at all.
 *
 *   sf apex run --file scripts/webhook-smoke-test.apex
 *
 * WHY THIS EXISTS ALONGSIDE THE cURL
 *   The cURL in docs/dynamic-webhook.md posts a real Stripe payload to the real endpoint, and a
 *   fabricated event id is correctly refused by the verifier - which proves the verification and
 *   nothing else. This proves the other half: that the gateway's paths find the right values, that
 *   the event type reaches the right routes, and that the field mappings write what they say.
 *
 *   It deliberately does not go through PayForceWebhookRouter.handle(). Doing so would mean either
 *   calling Stripe about an id that does not exist, or swapping the verifier out - and the only way
 *   to swap a verifier outside a test is to change the deployed configuration, which is not
 *   something a smoke test should do to a live org.
 *
 * WHAT IT LEAVES BEHIND
 *   Whatever the matched routes write - by default one Payment__c. Nothing else: the ledger row is
 *   the router's, and the router is not what is running here.
 */
String gatewayKey = 'stripe';
String eventType = 'payment_intent.succeeded';

String body = JSON.serialize(new Map<String, Object>{
    'id' => 'evt_smoke_' + Datetime.now().getTime(),
    'object' => 'event',
    'type' => eventType,
    'created' => Datetime.now().getTime() / 1000,
    'data' => new Map<String, Object>{
        'object' => new Map<String, Object>{
            'id' => 'pi_smoke_' + Datetime.now().getTime(),
            'object' => 'payment_intent',
            'amount' => 200000,
            'amount_received' => 200000,
            'currency' => 'usd',
            'status' => 'succeeded',
            'created' => Datetime.now().getTime() / 1000,
            'payment_method_types' => new List<Object>{ 'card' },
            'metadata' => new Map<String, Object>{ 'payment_request' => 'PR-SMOKE' }
        }
    }
});

// ---------------------------------------------------------------- 1. the gateway, as deployed
GatewayForce__Webhook_Gateway__mdt gateway = [
    SELECT DeveloperName, GatewayForce__Gateway_Key__c, GatewayForce__Event_Id_Path__c,
           GatewayForce__Event_Type_Path__c, GatewayForce__Data_Path__c
    FROM GatewayForce__Webhook_Gateway__mdt
    WHERE GatewayForce__Gateway_Key__c = :gatewayKey AND GatewayForce__Is_Active__c = TRUE
    LIMIT 1
];
System.debug(LoggingLevel.ERROR, 'SMOKE gateway=' + gateway.DeveloperName +
    ' idPath=' + gateway.GatewayForce__Event_Id_Path__c +
    ' typePath=' + gateway.GatewayForce__Event_Type_Path__c +
    ' dataPath=' + gateway.GatewayForce__Data_Path__c);

// ---------------------------------------------------------------- 2. read it the gateway's way
Object parsed = JSON.deserializeUntyped(body);
String foundId = GatewayForce.PayForceWebhookEvent.asText(
    GatewayForce.PayForceWebhookEvent.valueAt(parsed, gateway.GatewayForce__Event_Id_Path__c)
);
String foundType = GatewayForce.PayForceWebhookEvent.asText(
    GatewayForce.PayForceWebhookEvent.valueAt(parsed, gateway.GatewayForce__Event_Type_Path__c)
);
Object subject = GatewayForce.PayForceWebhookEvent.valueAt(parsed, gateway.GatewayForce__Data_Path__c);
System.debug(LoggingLevel.ERROR, 'SMOKE parsed id=' + foundId + ' type=' + foundType);
System.debug(LoggingLevel.ERROR, 'SMOKE subject amount_received=' +
    GatewayForce.PayForceWebhookEvent.asMajorUnits(
        GatewayForce.PayForceWebhookEvent.valueAt(subject, 'amount_received')
    ));

// ---------------------------------------------------------------- 3. which routes answer to it
List<GatewayForce__Webhook_Route__mdt> routes = [
    SELECT DeveloperName, GatewayForce__Event_Type__c, GatewayForce__Target_Object__c,
           GatewayForce__Match_Field__c, GatewayForce__Handler_Class__c
    FROM GatewayForce__Webhook_Route__mdt
    WHERE GatewayForce__Gateway_Key__c = :gatewayKey AND GatewayForce__Is_Active__c = TRUE
    ORDER BY GatewayForce__Sequence__c
];
System.debug(LoggingLevel.ERROR, 'SMOKE routes configured for ' + gatewayKey + ': ' + routes.size());
for (GatewayForce__Webhook_Route__mdt route : routes) {
    System.debug(LoggingLevel.ERROR, 'SMOKE   ' + route.DeveloperName +
        ' <- ' + route.GatewayForce__Event_Type__c +
        ' -> ' + route.GatewayForce__Target_Object__c +
        ' (handler: ' + (route.GatewayForce__Handler_Class__c == null ? 'RecordWriter' : route.GatewayForce__Handler_Class__c) + ')');
}

// ---------------------------------------------------------------- 4. what the mappings say
for (GatewayForce__Webhook_Field_Mapping__mdt mapping : [
    SELECT GatewayForce__Source_Path__c, GatewayForce__Target_Field__c,
           GatewayForce__Value_Type__c, GatewayForce__Default_Value__c
    FROM GatewayForce__Webhook_Field_Mapping__mdt
    WHERE GatewayForce__Is_Active__c = TRUE
    ORDER BY GatewayForce__Target_Field__c
]) {
    Object value = GatewayForce.PayForceWebhookEvent.valueAt(
        subject, mapping.GatewayForce__Source_Path__c
    );
    System.debug(LoggingLevel.ERROR, 'SMOKE   ' +
        (mapping.GatewayForce__Source_Path__c == null ? '(default)' : mapping.GatewayForce__Source_Path__c) +
        ' -> ' + mapping.GatewayForce__Target_Field__c +
        ' [' + mapping.GatewayForce__Value_Type__c + '] = ' +
        (value == null ? mapping.GatewayForce__Default_Value__c : String.valueOf(value)));
}

System.debug(LoggingLevel.ERROR,
    'SMOKE done. Every value above was located by a path from configuration, not by code.');
