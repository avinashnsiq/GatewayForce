/**
 * Tests for PayForcePayPalAdapter.createOrder's two channels.
 *
 * The point of this class is the same as PayForceStripeAdapterTest's: assert on the request body
 * that actually goes on the wire, not just on what the adapter does with the reply. CHANNEL_REDIRECT
 * and CHANNEL_CARD build genuinely different bodies (application_context vs payment_source.card),
 * and getting that wrong either breaks the existing redirect flow or sends Card Fields a request
 * PayPal will reject - both are the kind of bug that only shows up against a real sandbox.
 *
 * Every order create is a two-call sequence - OAuth token, then the order itself - so the mock here
 * branches on the endpoint path rather than returning one fixed body the way PayForceGatewayMock
 * does; PayForceGatewayMock is built for a single-call adapter and is not reused here for that reason.
 */
@IsTest
private class PayForcePayPalAdapterTest {

    private static final String NC = 'GatewayForce_PayPal_Sandbox_Test';
    private static final String ACCESS_TOKEN = 'A21AAFakeAccessTokenForTestsOnly';
    private static final String ORDER_ID = '5O190127TN364715T';

    /** OAuth token, then the order create - branched on path, since one fixed body cannot answer both. */
    private class TwoCallPayPalMock implements HttpCalloutMock {
        private final Integer orderStatusCode;
        private final String orderBody;
        public HttpRequest lastOrderRequest;

        TwoCallPayPalMock(Integer orderStatusCode, String orderBody) {
            this.orderStatusCode = orderStatusCode;
            this.orderBody = orderBody;
        }

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            if (request.getEndpoint().contains('/oauth2/token')) {
                response.setStatusCode(200);
                response.setBody('{"access_token":"' + ACCESS_TOKEN + '","token_type":"Bearer","expires_in":32400}');
                return response;
            }
            this.lastOrderRequest = request;
            response.setStatusCode(this.orderStatusCode);
            response.setBody(this.orderBody);
            return response;
        }
    }

    private static Gateway_Connection__c testGateway() {
        return new Gateway_Connection__c(
            Named_Credential_API_Name__c = NC,
            Gateway_Name__c = 'PayPal',
            PayPal_Client_Id__c = 'test-client-id-80-characters-of-filler-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'.left(80),
            PayPal_Client_Secret__c = 'test-client-secret-80-characters-of-filler-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'.left(80)
        );
    }

    /*
     * Parameter deliberately not named "json" - Apex identifiers are case-insensitive, so a
     * parameter spelled that way shadows the JSON system class for the rest of this method and
     * JSON.deserializeUntyped(json) fails to compile ("from the type String").
     */
    private static Map<String, Object> asMap(String rawBody) {
        return (Map<String, Object>) JSON.deserializeUntyped(rawBody);
    }

    // ------------------------------------------------------------------ CHANNEL_REDIRECT (unchanged)

    @IsTest
    static void redirectChannelSendsApplicationContextAndReturnsApprovalUrl() {
        String body = '{"id":"' + ORDER_ID + '","status":"CREATED","links":[' +
            '{"rel":"self","href":"https://api.sandbox.paypal.com/v2/checkout/orders/' + ORDER_ID + '"},' +
            '{"rel":"approve","href":"https://www.sandbox.paypal.com/checkoutnow?token=' + ORDER_ID + '"}' +
        ']}';
        TwoCallPayPalMock mock = new TwoCallPayPalMock(201, body);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForcePayPalAdapter.OrderResult result = PayForcePayPalAdapter.createOrder(
            testGateway(), 6.00, 'USD', 'link-token-abc',
            'https://example.my.site.com/link?return=1', 'https://example.my.site.com/link?cancel=1'
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'A CREATED order with an approve link is a success.');
        Assert.areEqual(ORDER_ID, result.orderId, 'The order id from the response.');
        Assert.isTrue(
            result.approvalUrl != null && result.approvalUrl.contains('checkoutnow'),
            'The redirect channel returns the approve link the payer is sent to.'
        );
        Assert.isNull(result.payerActionUrl, 'No 3-D Secure challenge applies to the redirect channel.');

        Map<String, Object> sentBody = asMap(mock.lastOrderRequest.getBody());
        Assert.isTrue(sentBody.containsKey('application_context'), 'The redirect channel still sends application_context.');
        Assert.isFalse(sentBody.containsKey('payment_source'), 'The redirect channel never sends payment_source.');
    }

    // ------------------------------------------------------------------ CHANNEL_CARD (Card Fields)

    @IsTest
    static void cardChannelSendsPaymentSourceCardNotApplicationContext() {
        String body = '{"id":"' + ORDER_ID + '","status":"CREATED"}';
        TwoCallPayPalMock mock = new TwoCallPayPalMock(201, body);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForcePayPalAdapter.OrderResult result = PayForcePayPalAdapter.createOrder(
            testGateway(), 6.00, 'USD', 'link-token-abc',
            'https://example.my.site.com/link?return=1', 'https://example.my.site.com/link?cancel=1',
            PayForcePayPalAdapter.CHANNEL_CARD
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'A CREATED card order with an id is a success even with no approval link.');
        Assert.areEqual(ORDER_ID, result.orderId, 'The order id from the response.');
        Assert.isNull(result.approvalUrl, 'Card Fields never gets an approve-on-PayPal link.');
        Assert.isNull(result.payerActionUrl, 'No 3-D Secure challenge was reported for this order.');

        Map<String, Object> sentBody = asMap(mock.lastOrderRequest.getBody());
        Assert.isFalse(sentBody.containsKey('application_context'), 'Card Fields never sends application_context.');
        Assert.isTrue(sentBody.containsKey('payment_source'), 'Card Fields sends payment_source.card.');

        Map<String, Object> paymentSource = (Map<String, Object>) sentBody.get('payment_source');
        Map<String, Object> card = (Map<String, Object>) paymentSource.get('card');
        Assert.isFalse(card.containsKey('number'), 'No PAN is ever placed in this body - Card Fields attaches it client-side.');
        Assert.isFalse(card.containsKey('security_code'), 'No CVV is ever placed in this body either.');

        Map<String, Object> attributes = (Map<String, Object>) card.get('attributes');
        Map<String, Object> verification = (Map<String, Object>) attributes.get('verification');
        Assert.areEqual(
            'SCA_WHEN_REQUIRED', verification.get('method'),
            'PayPal is asked for a 3-D Secure challenge only when the card issuer requires it.'
        );

        Map<String, Object> experienceContext = (Map<String, Object>) card.get('experience_context');
        Assert.areEqual(
            'https://example.my.site.com/link?return=1', experienceContext.get('return_url'),
            'The 3-D Secure fallback return_url lives under experience_context for this channel, not application_context.'
        );
        Assert.areEqual('https://example.my.site.com/link?cancel=1', experienceContext.get('cancel_url'));
    }

    @IsTest
    static void cardChannelSurfacesThePayerActionLinkWhen3dSecureIsRequired() {
        String body = '{"id":"' + ORDER_ID + '","status":"PAYER_ACTION_REQUIRED","links":[' +
            '{"rel":"self","href":"https://api.sandbox.paypal.com/v2/checkout/orders/' + ORDER_ID + '"},' +
            '{"rel":"payer-action","href":"https://www.sandbox.paypal.com/payer-action/' + ORDER_ID + '"}' +
        ']}';
        Test.setMock(HttpCalloutMock.class, new TwoCallPayPalMock(201, body));

        Test.startTest();
        PayForcePayPalAdapter.OrderResult result = PayForcePayPalAdapter.createOrder(
            testGateway(), 6.00, 'USD', 'link-token-abc', 'https://example.my.site.com/link?return=1',
            'https://example.my.site.com/link?cancel=1', PayForcePayPalAdapter.CHANNEL_CARD
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'PAYER_ACTION_REQUIRED still means the order was created successfully.');
        Assert.areEqual(ORDER_ID, result.orderId);
        Assert.isTrue(
            result.payerActionUrl != null && result.payerActionUrl.contains('payer-action'),
            'The payer-action link is surfaced so the page can send the payer to complete 3-D Secure.'
        );
    }

    @IsTest
    static void cardChannelReportsAGatewayDeclineAsFailure() {
        String body = '{"name":"UNPROCESSABLE_ENTITY","details":[{"issue":"INSTRUMENT_DECLINED",' +
            '"description":"The instrument presented was either declined by the processor or bank, ' +
            'or it can not be used for this payment."}]}';
        Test.setMock(HttpCalloutMock.class, new TwoCallPayPalMock(422, body));

        Test.startTest();
        PayForcePayPalAdapter.OrderResult result = PayForcePayPalAdapter.createOrder(
            testGateway(), 6.00, 'USD', 'link-token-abc', null, null, PayForcePayPalAdapter.CHANNEL_CARD
        );
        Test.stopTest();

        Assert.isFalse(result.success, 'A 422 from PayPal is a failure, not a success with an empty order.');
        Assert.isTrue(
            result.errorMessage != null && result.errorMessage.contains('declined'),
            'PayPal\'s own description reaches the caller: ' + result.errorMessage
        );
    }

    // ------------------------------------------------------------------ refund request key

    private static final String CAPTURE_ID = '3C679366HH908993F';
    private static final String REFUND_OK = '{"id":"1AB23456CD789012E","status":"COMPLETED"}';

    private static String refundKey(Gateway_Connection__c gateway, Decimal amount, String scope) {
        TwoCallPayPalMock mock = new TwoCallPayPalMock(201, REFUND_OK);
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceGatewayService.AuthResult result = scope == null
            ? PayForcePayPalAdapter.refundCapture(gateway, CAPTURE_ID, amount, 'USD')
            : PayForcePayPalAdapter.refundCapture(gateway, CAPTURE_ID, amount, 'USD', scope);
        Assert.isTrue(result.success, 'A COMPLETED refund is a success: ' + result.errorMessage);
        return mock.lastOrderRequest.getHeader('PayPal-Request-Id');
    }

    @IsTest
    static void aSecondRefundOfTheSameAmountIsADifferentRequestToPayPal() {
        // PayPal replays the first answer for a repeated PayPal-Request-Id. A refund of $10 after another
        // $10 on the same capture used to send the same key, so the second never reached PayPal's books.
        Test.startTest();
        String first = refundKey(testGateway(), 10.00, '0.00');
        String second = refundKey(testGateway(), 10.00, '10.00');
        Test.stopTest();

        Assert.isNotNull(first);
        Assert.areNotEqual(first, second, 'The same amount after something was already refunded must be a new request.');
    }

    @IsTest
    static void aRetryOfTheSameRefundStillReplaysInsteadOfRefundingTwice() {
        // A double click asks in the same state, so the key is the same and PayPal replays the first refund.
        Test.startTest();
        String first = refundKey(testGateway(), 10.00, '10.00');
        String again = refundKey(testGateway(), 10.00, '10.00');
        Test.stopTest();

        Assert.areEqual(first, again, 'The same refund asked for twice in the same state must keep its key.');
    }

    @IsTest
    static void refundWithNoScopeKeepsTheKeyItAlwaysHad() {
        Test.startTest();
        String legacy = refundKey(testGateway(), 10.00, null);
        String blankScope = refundKey(testGateway(), 10.00, '');
        Test.stopTest();

        Assert.areEqual(legacy, blankScope, 'No scope and a blank scope are the same request.');
    }
}
