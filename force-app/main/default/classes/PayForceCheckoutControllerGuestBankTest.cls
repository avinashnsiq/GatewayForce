/**
 * Tests for PayForceCheckoutControllerGuest.prepareBankPayment - the ACH sibling of preparePayment,
 * kept separate from PayForceCheckoutControllerGuestTest for the same reason the Community
 * controller's own bank test is: one more audience of tests without growing an already large file.
 */
@IsTest
private class PayForceCheckoutControllerGuestBankTest {

    private static final Decimal AMOUNT = 500;
    private static final String LIVE_TOKEN = 'pf_guest_ach_token_7c40ab9e';
    private static final String INTENT = 'pi_test_guest_ach';

    private class Scenario {
        Merchant__c merchant;
        Gateway_Connection__c gateway;
        Payment_Request__c request;
        Payment_Link__c link;
    }

    private static Scenario scenario() {
        Scenario s = new Scenario();
        s.merchant = PayForceTestDataFactory.merchant();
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
    static void prepareBankPaymentOnALiveGuestLinkAsksStripeForABankOnlyIntent() {
        Scenario s = scenario();
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutControllerGuest.prepareBankPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isTrue(result.success, 'A valid guest link with a configured gateway must produce an intent.');
        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('us_bank_account', form.get('payment_method_types[0]'));
    }

    @IsTest
    static void prepareBankPaymentRefusesALinkRaisedForTheCommunityAudience() {
        Scenario s = scenario();
        update new Payment_Link__c(Id = s.link.Id, Recipient_User_Type__c = 'Community');
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutControllerGuest.prepareBankPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isFalse(result.success, 'A Community link must never be servable through the guest controller.');
        Assert.isNull(mock.lastRequest, 'The audience gate must refuse before any callout is made.');
    }

    // ------------------------------------------------------------------ pendingVerification

    /** What Stripe reports for a confirmed ACH intent still awaiting microdeposit verification. */
    private static String requiresActionJson() {
        return '{"id":"' + INTENT + '","status":"requires_action","amount":50000,"currency":"usd",' +
            '"metadata":{"link_token":"' + LIVE_TOKEN + '"},' +
            '"next_action":{"type":"verify_with_microdeposits","verify_with_microdeposits":' +
            '{"hosted_verification_url":"https://payments.stripe.com/microdeposit/test_abc"}}}';
    }

    @IsTest
    static void confirmingAnIntentAwaitingMicrodepositVerificationRedirectsRatherThanFails() {
        Scenario s = scenario();
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, requiresActionJson()));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmPayment(LIVE_TOKEN, INTENT, null, 'Test Payer', 'ACH');
        Test.stopTest();

        Assert.isTrue(result.success, 'Stripe accepted the bank account - this is not a failure.');
        Assert.areEqual('https://payments.stripe.com/microdeposit/test_abc', result.redirectUrl);

        Payment__c payment = [SELECT Status__c, Gateway_Transaction_Token__c FROM Payment__c WHERE Id = :result.paymentId];
        Assert.areEqual('Pending', payment.Status__c);
        Assert.areEqual(INTENT, payment.Gateway_Transaction_Token__c);

        Payment_Link__c untouched = [SELECT Use_Count__c FROM Payment_Link__c WHERE Id = :s.link.Id];
        Assert.areEqual(0, untouched.Use_Count__c,
            'The link must not be spent until Stripe actually confirms the payment, days from now.');
    }

    /**
     * A second confirmPayment call for the same still-pending intent - see
     * PayForceCheckoutControllerBankTest's own copy of this comment for why the earlier row is
     * inserted directly rather than by calling confirmPayment twice in this one test method.
     */
    @IsTest
    static void confirmingAPendingIntentASecondTimeUpdatesTheExistingRowRatherThanDuplicatingIt() {
        Scenario s = scenario();
        Payment__c earlier = new Payment__c(
            Status__c = 'Pending',
            Amount__c = AMOUNT,
            Merchant__c = s.merchant.Id,
            Gateway_Transaction_Token__c = INTENT,
            Payment_Link__c = s.link.Id,
            Payment_Type__c = 'Generate Link',
            Initiation_Channel__c = 'Payment Link'
        );
        insert earlier;

        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, requiresActionJson()));

        Test.startTest();
        PayForceGatewayService.AuthResult second =
            PayForceCheckoutControllerGuest.confirmPayment(LIVE_TOKEN, INTENT, null, 'Test Payer', 'ACH');
        Test.stopTest();

        Assert.areEqual(earlier.Id, second.paymentId, 'The existing Pending row must be reused, not duplicated.');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Payment__c WHERE Gateway_Transaction_Token__c = :INTENT],
            'One real payment attempt must never leave more than one row behind.'
        );
    }
}
