/**
 * Tests for refunding and voiding an Authorize.Net payment, and for sending a refund to the gateway that
 * TOOK the payment rather than the one that is active today.
 *
 * Authorize.Net refunds only a settled payment; an unsettled one can only be voided, and a void cancels the
 * whole payment. Every refund therefore starts with a lookup of the transaction and the second call follows
 * what that says, so the mock here answers a sequence of calls and the tests assert on what was actually sent.
 */
@IsTest
private class PayForceAuthorizeNetRefundTest {

    private static final String OK_MESSAGES = '"messages":{"resultCode":"Ok","message":[{"code":"I00001","text":"Successful."}]}';

    private static final String APPROVED =
        '{"transactionResponse":{"responseCode":"1","transId":"60999999999",' +
        '"messages":[{"code":"1","description":"This transaction has been approved."}]},' + OK_MESSAGES + '}';

    private static final String REFUSED =
        '{"transactionResponse":{"responseCode":"3","transId":"0",' +
        '"errors":[{"errorCode":"54","errorText":"The referenced transaction does not meet the criteria for issuing a credit."}]},' +
        '"messages":{"resultCode":"Error","message":[{"code":"E00027","text":"The transaction was unsuccessful."}]}}';

    private static String details(String status, String paymentJson) {
        return '{"transaction":{"transId":"60123456789","transactionStatus":"' + status + '","authAmount":25.00' +
            (paymentJson == null ? '' : ',"payment":' + paymentJson) + '},' + OK_MESSAGES + '}';
    }

    private static final String CARD = '{"creditCard":{"cardNumber":"XXXX4242","expirationDate":"XXXX"}}';
    private static final String BANK = '{"bankAccount":{"routingNumber":"XXXX0000","accountNumber":"XXXX1234","accountType":"checking"}}';

    /** Answers each callout with the next body, and keeps every request so a test can read what was sent. */
    private class SequenceMock implements HttpCalloutMock {
        private final List<String> bodies;
        public List<HttpRequest> requests = new List<HttpRequest>();

        SequenceMock(List<String> bodies) {
            this.bodies = bodies;
        }

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            HttpResponse response = new HttpResponse();
            response.setStatusCode(200);
            response.setBody(bodies[Math.min(requests.size() - 1, bodies.size() - 1)]);
            return response;
        }
    }

    private static Gateway_Connection__c authorizeNet(Merchant__c merchant, Boolean active) {
        Gateway_Connection__c g = PayForceTestDataFactory.gateway(merchant, active, 'Authorize.Net');
        g.Authorize_Net_Api_Login_Id__c = 'testLoginId';
        g.Authorize_Net_Transaction_Key__c = 'testTransactionKey';
        update g;
        return g;
    }

    private static PayForceGatewayService.AuthResult refund(Merchant__c m, Gateway_Connection__c g, Decimal amount) {
        return PayForceGatewayService.refund(m.Id, g.Id, '60123456789', amount, 'USD', '0.00');
    }

    // ------------------------------------------------------------------ settled: a refund

    @IsTest
    static void aSettledCardPaymentIsRefundedWithItsLastFourDigits() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('settledSuccessfully', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 10.00);
        Test.stopTest();

        Assert.isTrue(result.success, 'An approved refund is a success: ' + result.errorMessage);
        Assert.areEqual('60999999999', result.transactionToken, 'The refund\'s own transaction id comes back.');
        Assert.areEqual(2, mock.requests.size(), 'One lookup, then one refund.');

        String sent = mock.requests[1].getBody();
        Assert.isTrue(sent.contains('"transactionType":"refundTransaction"'), sent);
        Assert.isTrue(sent.contains('"amount":"10.00"'), 'A partial refund carries its own amount: ' + sent);
        Assert.isTrue(sent.contains('"cardNumber":"4242"'), 'Only the last four digits are sent: ' + sent);
        Assert.isTrue(sent.contains('"expirationDate":"XXXX"'), sent);
        Assert.isTrue(sent.contains('"refTransId":"60123456789"'), 'The refund points at the original transaction.');
        Assert.isTrue(
            sent.indexOf('"transactionType"') < sent.indexOf('"amount"')
                && sent.indexOf('"amount"') < sent.indexOf('"payment"')
                && sent.indexOf('"payment"') < sent.indexOf('"refTransId"'),
            'Authorize.Net rejects elements out of its own order: ' + sent
        );
    }

    @IsTest
    static void aSettledPaymentCanBeRefundedInFullToo() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('settledSuccessfully', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 25.00);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.isTrue(mock.requests[1].getBody().contains('"transactionType":"refundTransaction"'));
        Assert.isTrue(mock.requests[1].getBody().contains('"amount":"25.00"'));
    }

    @IsTest
    static void aRefusalFromAuthorizeNetIsAFailureWithItsReason() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        Test.setMock(HttpCalloutMock.class, new SequenceMock(new List<String>{ details('settledSuccessfully', CARD), REFUSED }));

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 10.00);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.contains('does not meet the criteria'), result.errorMessage);
    }

    @IsTest
    static void aSettledBankPaymentIsNotRefundedAndNothingIsSent() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('settledSuccessfully', BANK), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 10.00);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.contains('bank (ACH)'), result.errorMessage);
        Assert.areEqual(1, mock.requests.size(), 'Only the lookup went out; no refund was attempted.');
    }

    // ------------------------------------------------------------------ unsettled: a void, whole payment only

    @IsTest
    static void anUnsettledPaymentRefundedInFullIsVoided() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('capturedPendingSettlement', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 25.00);
        Test.stopTest();

        Assert.isTrue(result.success, 'The whole amount can be returned before settlement by cancelling: ' + result.errorMessage);
        String sent = mock.requests[1].getBody();
        Assert.isTrue(sent.contains('"transactionType":"voidTransaction"'), sent);
        Assert.isFalse(sent.contains('"amount"'), 'A void carries no amount: it cancels the whole payment.');
        Assert.isFalse(sent.contains('creditCard'), 'A void needs no card details.');
        Assert.isTrue(sent.contains('"refTransId":"60123456789"'));
    }

    @IsTest
    static void aHeldAuthorizationRefundedInFullIsVoidedToo() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('authorizedPendingCapture', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 25.00);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.isTrue(mock.requests[1].getBody().contains('"transactionType":"voidTransaction"'));
    }

    @IsTest
    static void aPartAmountOfAnUnsettledPaymentIsRefusedAndNeverBecomesAFullVoid() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('capturedPendingSettlement', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 10.00);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(PayForceGatewayService.AUTHORIZE_NET_NOT_SETTLED_PARTIAL_MESSAGE, result.errorMessage);
        Assert.areEqual(1, mock.requests.size(), 'Only the lookup went out: a part of an unsettled payment is never sent as a void.');
    }

    // ------------------------------------------------------------------ other states

    @IsTest
    static void aTransactionAlreadyVoidedOrRefundedSaysWhatItIs() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('voided', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, g, 25.00);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.contains('voided'), result.errorMessage);
        Assert.areEqual(1, mock.requests.size(), 'No second call for a payment that is already cancelled.');
    }

    @IsTest
    static void aLookupAuthorizeNetRefusesIsReportedNotSwallowed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = authorizeNet(m, true);
        Test.setMock(HttpCalloutMock.class, new SequenceMock(new List<String>{
            '{"messages":{"resultCode":"Error","message":[{"code":"E00040","text":"The record cannot be found."}]}}'
        }));

        Test.startTest();
        String thrown;
        try {
            refund(m, g, 10.00);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = e.getMessage();
        }
        Test.stopTest();

        Assert.isNotNull(thrown, 'A transaction Authorize.Net cannot find is an error, not a silent success.');
        Assert.isTrue(thrown.contains('cannot be found'), thrown);
    }

    // ------------------------------------------------------------------ routing

    @IsTest
    static void aRefundGoesToTheGatewayThatTookThePaymentNotTheActiveOne() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        // PayPal is active today; the payment being refunded was taken on Authorize.Net.
        PayForceTestDataFactory.gateway(m, true, 'PayPal');
        Gateway_Connection__c authNet = authorizeNet(m, false);
        SequenceMock mock = new SequenceMock(new List<String>{ details('settledSuccessfully', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(m, authNet, 10.00);
        Test.stopTest();

        Assert.isTrue(result.success, 'The refund succeeded on the gateway that took the payment.');
        for (HttpRequest request : mock.requests) {
            Assert.isTrue(request.getEndpoint().endsWith('/xml/v1/request.api'), 'Every call went to Authorize.Net: ' + request.getEndpoint());
        }
    }

    @IsTest
    static void aPaymentWithNoRecordedGatewayStillUsesTheActiveOne() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        authorizeNet(m, true);
        SequenceMock mock = new SequenceMock(new List<String>{ details('settledSuccessfully', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceGatewayService.refund(m.Id, null, '60123456789', 10.00, 'USD', '0.00');
        Test.stopTest();

        Assert.isTrue(result.success, 'No connection on the payment falls back to the active gateway as before.');
    }

    @IsTest
    static void aConnectionBelongingToAnotherMerchantIsNeverUsed() {
        Merchant__c mine = PayForceTestDataFactory.merchant();
        authorizeNet(mine, true);
        Merchant__c other = PayForceTestDataFactory.merchant();
        Gateway_Connection__c theirs = PayForceTestDataFactory.gateway(other, true, 'PayPal');
        SequenceMock mock = new SequenceMock(new List<String>{ details('settledSuccessfully', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = refund(mine, theirs, 10.00);
        Test.stopTest();

        Assert.isTrue(result.success, 'Another merchant\'s connection id is ignored; this merchant\'s active gateway answers.');
        Assert.isTrue(mock.requests[0].getEndpoint().endsWith('/xml/v1/request.api'));
    }

    @IsTest
    static void theRefundDialogsControllerRefundsAnOlderPaymentOnItsOwnGatewayAfterASwitch() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c authNet = authorizeNet(m, false);
        PayForceTestDataFactory.gateway(m, true, 'PayPal');
        Payment__c payment = PayForceTestDataFactory.capturedPayment(m, authNet, 25.00);
        SequenceMock mock = new SequenceMock(new List<String>{ details('capturedPendingSettlement', CARD), APPROVED });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.refundPayment(payment.Id, 25.00, 'Customer Request');
        Test.stopTest();

        Assert.areEqual('Processed', row.status, 'The full payment was voided on Authorize.Net: ' + row.failureReason);
        Assert.areEqual(
            'Refunded', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'The payment is recorded as refunded.'
        );
    }

    @IsTest
    static void aPartRefundOfAnUnsettledPaymentLeavesThePaymentAloneAndExplainsWhy() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c authNet = authorizeNet(m, true);
        Payment__c payment = PayForceTestDataFactory.capturedPayment(m, authNet, 25.00);
        Test.setMock(HttpCalloutMock.class, new SequenceMock(new List<String>{ details('capturedPendingSettlement', CARD), APPROVED }));

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.refundPayment(payment.Id, 5.00, 'Customer Request');
        Test.stopTest();

        Assert.areEqual('Refund Failed', row.status);
        Assert.areEqual(PayForceGatewayService.AUTHORIZE_NET_NOT_SETTLED_PARTIAL_MESSAGE, row.failureReason);
        Assert.areEqual('Captured', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c, 'The payment is unchanged.');
    }
}
