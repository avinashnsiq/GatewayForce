/**
 * Tests for PayForceCheckoutController.prepareUpiPayment - the UPI sibling of prepareBankPayment.
 * Kept separate from PayForceCheckoutControllerTest for the same reason
 * PayForceCheckoutControllerBankTest is.
 */
@IsTest
private class PayForceCheckoutControllerUpiTest {

    private static final Decimal AMOUNT = 500;
    private static final String LIVE_TOKEN = 'pf_upi_token_7c43af2b';
    private static final String INTENT = 'pi_test_upi';

    private class Scenario {
        Merchant__c merchant;
        Gateway_Connection__c gateway;
        Payment_Request__c request;
        Payment_Link__c link;
    }

    private static Scenario scenario(String currencyCode) {
        Scenario s = new Scenario();
        s.merchant = PayForceTestDataFactory.merchant();
        update new Merchant__c(Id = s.merchant.Id, Default_Currency__c = currencyCode);
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = s.gateway.Id, Publishable_Key__c = 'pk_test_123');
        s.request = PayForceTestDataFactory.request(s.merchant, AMOUNT);
        s.link = PayForceTestDataFactory.link(s.request, LIVE_TOKEN);
        return s;
    }

    private class IntentMock implements HttpCalloutMock {
        HttpRequest lastRequest;

        public HttpResponse respond(HttpRequest request) {
            lastRequest = request;
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            response.setBody(
                '{"id":"' + INTENT + '","client_secret":"' + INTENT + '_secret","status":"requires_capture"}'
            );
            return response;
        }
    }

    private static Map<String, String> formOf(HttpRequest request) {
        Map<String, String> out = new Map<String, String>();
        for (String pair : request.getBody().split('&')) {
            List<String> kv = pair.split('=');
            out.put(
                EncodingUtil.urlDecode(kv[0], 'UTF-8'),
                kv.size() > 1 ? EncodingUtil.urlDecode(kv[1], 'UTF-8') : ''
            );
        }
        return out;
    }

    @IsTest
    static void prepareUpiPaymentOnALiveInrLinkAsksStripeForAUpiOnlyIntent() {
        Scenario s = scenario('INR');
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareUpiPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isTrue(result.success, 'A valid INR link with a configured gateway must produce an intent.');
        Assert.areEqual(INTENT, result.intentId);
        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('upi', form.get('payment_method_types[0]'));
        Assert.isFalse(form.containsKey('capture_method'), 'UPI never asserts manual capture - see createUpiPaymentIntent.');
        Assert.areEqual('inr', form.get('currency'));
    }

    @IsTest
    static void prepareUpiPaymentRefusesANonInrLinkWithoutCallingTheGateway() {
        Scenario s = scenario('USD');
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareUpiPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('UPI is only available for payments in INR.', result.errorMessage);
        Assert.isNull(mock.lastRequest, 'A currency refusal must never reach the gateway at all.');
    }

    @IsTest
    static void prepareUpiPaymentRejectsATokenThatIsNotALiveLink() {
        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareUpiPayment('not-a-real-token', null);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('This payment link is not valid.', result.errorMessage);
    }

    @IsTest
    static void prepareUpiPaymentRejectsAnExpiredLinkWithoutCallingTheGateway() {
        Scenario s = scenario('INR');
        update new Payment_Link__c(Id = s.link.Id, Expiry_Date__c = System.now().addDays(-1));
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareUpiPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNull(mock.lastRequest, 'An expired link must never reach the gateway at all.');
    }

    // ------------------------------------------------------------------ enabledMethodsFor gating

    @IsTest
    static void checkoutContextOffersUpiOnlyOnAnInrLink() {
        Scenario s = scenario('INR');
        insert new Payment_Method__c(
            Name = 'UPI', Merchant__c = s.merchant.Id, Method_Type__c = 'UPI',
            Display_Label__c = 'UPI', Is_Enabled__c = true, Display_Order__c = 1
        );

        Test.startTest();
        PayForceCheckoutController.CheckoutContext ctx = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.isTrue(ctx.paymentMethods.contains('UPI'), 'UPI is enabled and this link is INR - it must be offered.');
    }

    @IsTest
    static void checkoutContextHidesUpiOnAUsdLinkEvenWhenTheMerchantEnabledIt() {
        Scenario s = scenario('USD');
        insert new Payment_Method__c(
            Name = 'UPI', Merchant__c = s.merchant.Id, Method_Type__c = 'UPI',
            Display_Label__c = 'UPI', Is_Enabled__c = true, Display_Order__c = 1
        );

        Test.startTest();
        PayForceCheckoutController.CheckoutContext ctx = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.isFalse(
            ctx.paymentMethods.contains('UPI'),
            'UPI only ever settles in rupees - a USD link must never offer it, even if enabled.'
        );
    }
}
