/**
 * Tests for PayForceCheckoutController.prepareBankPayment - the ACH sibling of preparePayment.
 * Kept separate from PayForceCheckoutControllerTest for the same reason
 * PayForceCheckoutControllerAutoPayTest is: one more audience of tests without growing an already
 * large file.
 */
@IsTest
private class PayForceCheckoutControllerBankTest {

    private static final Decimal AMOUNT = 500;
    private static final String LIVE_TOKEN = 'pf_ach_token_9b21ef4a';
    private static final String INTENT = 'pi_test_ach';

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
    static void prepareBankPaymentOnALiveLinkAsksStripeForABankOnlyIntent() {
        Scenario s = scenario();
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareBankPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isTrue(result.success, 'A valid link with a configured gateway must produce an intent.');
        Assert.areEqual(INTENT, result.intentId);
        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('us_bank_account', form.get('payment_method_types[0]'));
        Assert.areEqual('50000', form.get('amount'), 'AMOUNT in whole dollars must still travel as cents.');
    }

    @IsTest
    static void prepareBankPaymentRejectsATokenThatIsNotALiveLink() {
        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareBankPayment('not-a-real-token', null);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('This payment link is not valid.', result.errorMessage);
    }

    @IsTest
    static void prepareBankPaymentRejectsAnExpiredLinkWithoutCallingTheGateway() {
        Scenario s = scenario();
        update new Payment_Link__c(Id = s.link.Id, Expiry_Date__c = System.now().addDays(-1));
        IntentMock mock = new IntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result =
            PayForceCheckoutController.prepareBankPayment(LIVE_TOKEN, null);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNull(mock.lastRequest, 'An expired link must never reach the gateway at all.');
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
            PayForceCheckoutController.confirmPayment(LIVE_TOKEN, INTENT, null, 'Test Payer', 'ACH');
        Test.stopTest();

        Assert.isTrue(result.success, 'Stripe accepted the bank account - this is not a failure.');
        Assert.areEqual(
            'https://payments.stripe.com/microdeposit/test_abc', result.redirectUrl,
            'The page must be told exactly where Stripe needs the payer to go next.'
        );

        Payment__c payment = [SELECT Status__c, Gateway_Transaction_Token__c, Payment_Link__c FROM Payment__c WHERE Id = :result.paymentId];
        Assert.areEqual('Pending', payment.Status__c, 'Neither Authorized nor Captured - nothing has been taken or held.');
        Assert.areEqual(INTENT, payment.Gateway_Transaction_Token__c, 'The webhook must be able to find this row later.');

        Payment_Link__c untouched = [SELECT Use_Count__c FROM Payment_Link__c WHERE Id = :s.link.Id];
        Assert.areEqual(0, untouched.Use_Count__c,
            'The link must not be spent until Stripe actually confirms the payment, days from now.');
        Payment_Request__c stillSent = [SELECT Status__c FROM Payment_Request__c WHERE Id = :s.request.Id];
        Assert.areEqual('Sent', stillSent.Status__c, 'The request must not be marked Paid for a payment that has not happened.');
    }

    /**
     * Simulates a SECOND confirmPayment call reaching a link that already has a Pending row for this
     * exact intent - a second "Pay securely" press, or confirmUsBankAccountPayment's own
     * timeout-then-late-answer race. See pendingVerification's own header.
     *
     * The earlier row is inserted directly with plain DML rather than by calling confirmPayment
     * twice in this one test method: two real payer actions are two separate Apex transactions in
     * production (each one commits before the client can call again), but two confirmPayment calls
     * in the SAME test method share one transaction, and Salesforce refuses a callout that comes
     * after a DML statement already pending in that same transaction ("You have uncommitted work
     * pending"). Building the earlier row without a callout is what makes a single, real callout in
     * this test represent the second call honestly.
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
            PayForceCheckoutController.confirmPayment(LIVE_TOKEN, INTENT, null, 'Test Payer', 'ACH');
        Test.stopTest();

        Assert.areEqual(earlier.Id, second.paymentId, 'The existing Pending row must be reused, not duplicated.');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Payment__c WHERE Gateway_Transaction_Token__c = :INTENT],
            'One real payment attempt must never leave more than one row behind.'
        );
    }

    /**
     * Once the webhook has already resolved a Pending row - Captured or Failed - a payer's browser
     * calling back late (the same race as above, but after the outcome is already known) must never
     * overwrite what Stripe actually reported.
     */
    @IsTest
    static void confirmingAnIntentAlreadyResolvedByTheWebhookLeavesItAlone() {
        Scenario s = scenario();
        Payment__c resolved = new Payment__c(
            Status__c = 'Captured',
            Amount__c = AMOUNT,
            Merchant__c = s.merchant.Id,
            Gateway_Transaction_Token__c = INTENT,
            Payment_Link__c = s.link.Id,
            Payment_Type__c = 'Generate Link',
            Initiation_Channel__c = 'Payment Link'
        );
        insert resolved;

        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, requiresActionJson()));

        Test.startTest();
        PayForceGatewayService.AuthResult late =
            PayForceCheckoutController.confirmPayment(LIVE_TOKEN, INTENT, null, 'Test Payer', 'ACH');
        Test.stopTest();

        Assert.areEqual(resolved.Id, late.paymentId);
        Assert.areEqual(
            'Captured', [SELECT Status__c FROM Payment__c WHERE Id = :resolved.Id].Status__c,
            'A late callback must never revert an outcome the webhook already recorded.'
        );
    }

    @IsTest
    static void confirmingAnIntentAwaitingVerificationForAnotherLinkIsRefused() {
        // requiresActionJson's own intent names LIVE_TOKEN in its metadata - a second, real link
        // with a DIFFERENT token is the one being confirmed against here, matching the shape of
        // somebody replaying an id that names somebody else's payment.
        Scenario s = scenario();
        Payment_Request__c otherRequest = PayForceTestDataFactory.request(s.merchant, AMOUNT);
        PayForceTestDataFactory.link(otherRequest, 'a_different_links_own_token');
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, requiresActionJson()));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.confirmPayment(
            'a_different_links_own_token', INTENT, null, 'Test Payer', 'ACH'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNull(result.redirectUrl, 'A mismatched link must never be told where to redirect.');
    }
}
