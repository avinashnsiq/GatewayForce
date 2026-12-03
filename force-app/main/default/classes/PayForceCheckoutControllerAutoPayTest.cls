/**
 * Tests for the Auto Pay EMI additions to PayForceCheckoutController -
 * preparePaymentWithAutoPay and confirmPaymentWithAutoPay - kept separate from
 * PayForceCheckoutControllerTest so that already-large file does not have to grow by another
 * audience of tests to review. The original preparePayment/confirmPayment are untouched and
 * still covered where they always were.
 */
@IsTest
private class PayForceCheckoutControllerAutoPayTest {

    private static final Decimal AMOUNT = 1200;
    private static final String LIVE_TOKEN = 'pf_autopay_token_4c1d90ab';
    private static final String CUSTOMER_ID = 'cus_test_4c1d90ab';
    private static final String PAYMENT_METHOD_ID = 'pm_test_2f9a64de';
    private static final String INTENT = 'pi_test_autopay';

    private class Scenario {
        Merchant__c merchant;
        Gateway_Connection__c gateway;
        Payment_Request__c request;
        Payment_Link__c link;
    }

    /** An EMI plan of six equal instalments, none paid, on an active Stripe-gateway link. */
    private static Scenario emiScenario() {
        Scenario s = new Scenario();
        s.merchant = PayForceTestDataFactory.merchant();
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = s.gateway.Id, Publishable_Key__c = 'pk_test_123');
        s.request = PayForceTestDataFactory.request(s.merchant, AMOUNT);
        update new Payment_Request__c(
            Id = s.request.Id,
            Payment_Type__c = 'EMI',
            EMI_Principal_Amount__c = AMOUNT,
            EMI_Months__c = 6,
            EMI_Interest_Rate__c = 0,
            EMI_Monthly_Amount__c = 200,
            EMI_Total_Payable__c = AMOUNT,
            EMI_No_Cost__c = true
        );
        s.link = PayForceTestDataFactory.link(s.request, LIVE_TOKEN);
        return s;
    }

    /** Routes by endpoint: customer creation, intent creation/retrieval, and capture. */
    private class AutoPayMock implements HttpCalloutMock {
        Integer customerCalls = 0;
        HttpRequest lastCustomerRequest;
        HttpRequest lastIntentCreateRequest;
        String intentStatus = 'requires_capture';
        Integer captureStatusCode = 200;
        String captureBody;

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            String endpoint = request.getEndpoint();
            if (endpoint.contains('/v1/customers')) {
                customerCalls++;
                lastCustomerRequest = request;
                response.setBody('{"id":"' + CUSTOMER_ID + '","object":"customer"}');
            } else if (endpoint.contains('/capture')) {
                response.setStatusCode(captureStatusCode);
                response.setBody(String.isBlank(captureBody)
                    ? '{"id":"' + INTENT + '","status":"succeeded"}' : captureBody);
            } else if (request.getMethod() == 'GET') {
                // retrievePaymentIntent, after the payer's browser has "confirmed" it.
                response.setBody(
                    '{"id":"' + INTENT + '","status":"' + intentStatus + '","amount":20000,"currency":"usd",' +
                        '"metadata":{"link_token":"' + LIVE_TOKEN + '"},' +
                        '"payment_method":"' + PAYMENT_METHOD_ID + '","customer":"' + CUSTOMER_ID + '"}'
                );
            } else {
                lastIntentCreateRequest = request;
                response.setBody(
                    '{"id":"' + INTENT + '","client_secret":"' + INTENT + '_secret_test","status":"requires_capture"}'
                );
            }
            return response;
        }
    }

    private static Map<String, String> formOf(HttpRequest request) {
        Map<String, String> out = new Map<String, String>();
        for (String pair : request.getBody().split('&')) {
            List<String> kv = pair.split('=');
            out.put(kv[0], kv.size() > 1 ? EncodingUtil.urlDecode(kv[1], 'UTF-8') : '');
        }
        return out;
    }

    // ------------------------------------------------------------------ preparePaymentWithAutoPay

    @IsTest
    static void preparingWithAutoPayOnAnEmiPlanAsksStripeToSaveTheCard() {
        Scenario s = emiScenario();
        AutoPayMock mock = new AutoPayMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.preparePaymentWithAutoPay(LIVE_TOKEN, '1', true);
        Test.stopTest();

        Assert.isTrue(result.success, 'The intent is still created normally.');
        Assert.areEqual(1, mock.customerCalls, 'No saved customer yet, so one is minted.');
        Map<String, String> form = formOf(mock.lastIntentCreateRequest);
        Assert.areEqual('off_session', form.get('setup_future_usage'));
        Assert.areEqual(CUSTOMER_ID, form.get('customer'));
    }

    @IsTest
    static void preparingWithAutoPayFalseBehavesExactlyLikeBefore() {
        Scenario s = emiScenario();
        AutoPayMock mock = new AutoPayMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceCheckoutController.preparePaymentWithAutoPay(LIVE_TOKEN, '1', false);
        Test.stopTest();

        Assert.isFalse(
            formOf(mock.lastIntentCreateRequest).containsKey('setup_future_usage'),
            'Ticking nothing must ask Stripe to remember nothing.'
        );
    }

    @IsTest
    static void preparingWithAutoPayOnAnOrdinaryLinkIsIgnored() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = gateway.Id, Publishable_Key__c = 'pk_test_123');
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, AMOUNT);
        PayForceTestDataFactory.link(request, LIVE_TOKEN);
        AutoPayMock mock = new AutoPayMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceCheckoutController.preparePaymentWithAutoPay(LIVE_TOKEN, null, true);
        Test.stopTest();

        Assert.areEqual(0, mock.customerCalls, 'A link with no EMI plan has no "next instalment" to auto-charge.');
        Assert.isFalse(formOf(mock.lastIntentCreateRequest).containsKey('setup_future_usage'));
    }

    // ------------------------------------------------------------------ confirmPaymentWithAutoPay

    @IsTest
    static void confirmingWithAutoPayTurnsItOnWhenInstalmentsRemain() {
        Scenario s = emiScenario();
        Test.setMock(HttpCalloutMock.class, new AutoPayMock());

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.confirmPaymentWithAutoPay(
            LIVE_TOKEN, INTENT, '1', 'A Payer', 'Credit Card', true
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'The payment itself still succeeds.');
        Payment_Request__c after = [
            SELECT Auto_Pay_EMI__c, Stripe_Customer_Id__c, Stripe_Payment_Method_Id__c, Next_Auto_Charge_Date__c
            FROM Payment_Request__c WHERE Id = :s.request.Id
        ];
        Assert.isTrue(after.Auto_Pay_EMI__c, 'Five of six instalments remain, so auto-pay turns on.');
        Assert.areEqual(CUSTOMER_ID, after.Stripe_Customer_Id__c);
        Assert.areEqual(PAYMENT_METHOD_ID, after.Stripe_Payment_Method_Id__c);
        Assert.areEqual(Date.today().addMonths(1), after.Next_Auto_Charge_Date__c);
    }

    @IsTest
    static void confirmingWithAutoPayFalseNeverTurnsItOn() {
        Scenario s = emiScenario();
        Test.setMock(HttpCalloutMock.class, new AutoPayMock());

        Test.startTest();
        PayForceCheckoutController.confirmPaymentWithAutoPay(LIVE_TOKEN, INTENT, '1', null, null, false);
        Test.stopTest();

        Payment_Request__c after = [SELECT Auto_Pay_EMI__c FROM Payment_Request__c WHERE Id = :s.request.Id];
        Assert.isFalse(after.Auto_Pay_EMI__c, 'The payer never asked for it.');
    }

    @IsTest
    static void confirmingTheLastInstalmentNeverTurnsAutoPayOn() {
        Scenario s = emiScenario();
        update new Payment_Request__c(Id = s.request.Id, EMI_Instalments_Paid__c = '1,2,3,4,5');
        Test.setMock(HttpCalloutMock.class, new AutoPayMock());

        Test.startTest();
        PayForceCheckoutController.confirmPaymentWithAutoPay(
            LIVE_TOKEN, INTENT, '6', 'A Payer', 'Credit Card', true
        );
        Test.stopTest();

        Payment_Request__c after = [SELECT Auto_Pay_EMI__c, Status__c FROM Payment_Request__c WHERE Id = :s.request.Id];
        Assert.isFalse(after.Auto_Pay_EMI__c, 'Nothing is left to auto-charge once the plan is fully paid.');
        Assert.areEqual('Paid', after.Status__c);
    }

    @IsTest
    static void confirmingWithNoInstalmentClaimedNeverTurnsAutoPayOn() {
        Scenario s = emiScenario();
        Test.setMock(HttpCalloutMock.class, new AutoPayMock());

        Test.startTest();
        // No instalment number claimed - nothing is settled this time, so there is nothing to base
        // "instalments remain" on. Auto-pay is not worth turning on for a payment that settled none.
        PayForceCheckoutController.confirmPaymentWithAutoPay(
            LIVE_TOKEN, INTENT, null, 'A Payer', 'Credit Card', true
        );
        Test.stopTest();

        Payment_Request__c after = [SELECT Auto_Pay_EMI__c FROM Payment_Request__c WHERE Id = :s.request.Id];
        Assert.isFalse(after.Auto_Pay_EMI__c, 'Nothing was settled, so auto-pay stays off.');
    }
}
