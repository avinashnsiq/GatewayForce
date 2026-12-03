/**
 * Tests for PayForceAutoCapture.
 *
 * attempt() is exercised directly against a Gateway_Connection__c and a hand-built AuthResult,
 * because that is its whole contract - it does not touch a Payment_Link__c or a Payment__c itself.
 * How its outcome lands on a record is proven separately in the checkout controller tests, which
 * assert Captured/Auto on success and Authorized/Manual plus the recorded reason on failure.
 */
@isTest
private class PayForceAutoCaptureTest {

    private static final String INTENT_ID = 'pi_test_auto_capture';

    /** Routes by endpoint, since one transaction here makes only the capture callout. */
    private class CaptureMock implements HttpCalloutMock {
        Integer statusCode;
        String body;
        Integer callCount = 0;

        CaptureMock(Integer statusCode, String body) {
            this.statusCode = statusCode;
            this.body = body;
        }

        public HttpResponse respond(HttpRequest request) {
            callCount++;
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(statusCode);
            response.setBody(body);
            return response;
        }
    }

    /** Simulates a callout that never reached Stripe at all - a timeout, DNS, TLS failure. */
    private class ThrowingMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            throw new System.CalloutException('Read timed out.');
        }
    }

    private static Gateway_Connection__c stripeGateway() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        return PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
    }

    private static PayForceGatewayService.AuthResult held() {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = true;
        result.transactionToken = INTENT_ID;
        result.responseCode = 'requires_capture';
        return result;
    }

    // ------------------------------------------------------------------ takes the money

    @isTest
    static void aHeldStripeIntentIsCaptured() {
        Gateway_Connection__c gateway = stripeGateway();
        CaptureMock mock = new CaptureMock(200, '{"id":"' + INTENT_ID + '","status":"succeeded"}');
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceGatewayService.AuthResult result = held();

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual(1, mock.callCount, 'Exactly one capture callout is made.');
        Assert.areEqual('succeeded', result.responseCode, 'A captured intent is rewritten to succeeded.');
        Assert.isTrue(String.isBlank(result.autoCaptureError), 'A successful capture leaves no reason behind.');
    }

    @isTest
    static void aCaptureThatIsStillProcessingIsNotAnAutoCaptureFailure() {
        Gateway_Connection__c gateway = stripeGateway();
        // Stripe's ordinary answer to capturing an ACH debit: accepted, not yet cleared.
        CaptureMock mock = new CaptureMock(200, '{"id":"' + INTENT_ID + '","status":"processing"}');
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceGatewayService.AuthResult result = held();

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual(1, mock.callCount, 'Exactly one capture callout is made.');
        Assert.areEqual('processing', result.responseCode,
            'A capture Stripe accepted but has not settled is reported as processing, not succeeded.');
        Assert.isTrue(String.isBlank(result.autoCaptureError),
            'Nothing failed - a bank debit taking days to clear is not a reason for an operator to capture by hand.');
    }

    // ------------------------------------------------------------------ falls back to manual

    @isTest
    static void aDeclinedCaptureLeavesTheAuthorisationAlone() {
        Gateway_Connection__c gateway = stripeGateway();
        Test.setMock(
            HttpCalloutMock.class,
            new CaptureMock(402, '{"error":{"code":"card_declined","message":"The card was declined on capture."}}')
        );
        PayForceGatewayService.AuthResult result = held();

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual('requires_capture', result.responseCode,
            'A failed capture must not be reported as if the money moved.');
        Assert.isTrue(result.autoCaptureError.contains('card_declined'),
            'The reason a human needs to capture manually is kept, not swallowed.');
    }

    @isTest
    static void aCalloutFailureLeavesTheAuthorisationAlone() {
        Gateway_Connection__c gateway = stripeGateway();
        Test.setMock(HttpCalloutMock.class, new ThrowingMock());
        PayForceGatewayService.AuthResult result = held();

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual('requires_capture', result.responseCode, 'A callout that never reached Stripe changes nothing.');
        Assert.isNotNull(result.autoCaptureError, 'Something in Salesforce should say why this one needs a hand.');
    }

    // ------------------------------------------------------------------ does not run at all

    @isTest
    static void aDeclinedAuthorizationIsNeverOfferedForCapture() {
        Gateway_Connection__c gateway = stripeGateway();
        CaptureMock mock = new CaptureMock(200, '{"id":"' + INTENT_ID + '","status":"succeeded"}');
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        result.responseCode = 'card_declined';

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual(0, mock.callCount, 'A decline never reached the point of holding money to capture.');
    }

    @isTest
    static void anAlreadySettledResultIsLeftAlone() {
        Gateway_Connection__c gateway = stripeGateway();
        CaptureMock mock = new CaptureMock(200, '{"id":"' + INTENT_ID + '","status":"succeeded"}');
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceGatewayService.AuthResult result = held();
        result.responseCode = 'succeeded';

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual(0, mock.callCount, 'Nothing is held, so there is nothing to capture.');
    }

    @isTest
    static void aNonStripeGatewayIsNeverSentThroughTheStripeAdapter() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);
        CaptureMock mock = new CaptureMock(200, '{"id":"' + INTENT_ID + '","status":"succeeded"}');
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceGatewayService.AuthResult result = held();

        Test.startTest();
        PayForceAutoCapture.attempt(gateway, result);
        Test.stopTest();

        Assert.areEqual(0, mock.callCount, 'A gateway this class does not speak is left to whatever recorded the hold.');
    }

    @isTest
    static void aNullResultIsIgnored() {
        Gateway_Connection__c gateway = stripeGateway();
        // No mock installed at all: any callout here would throw System.CalloutException.
        Test.startTest();
        PayForceAutoCapture.attempt(gateway, null);
        Test.stopTest();
        // Reaching this line without an exception is the assertion.
    }
}
