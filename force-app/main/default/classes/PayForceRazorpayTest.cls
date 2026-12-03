/**
 * Tests for the Razorpay integration: PayForceRazorpayAdapter (orders, signature, confirm, refund, ping),
 * its routing through PayForceGatewayService, and the two checkout controllers' prepare/confirm pair.
 *
 * Every Razorpay call is answered by a mock - no test here talks to Razorpay, and no real key appears
 * anywhere: the keys are throwaway strings.
 */
@IsTest
private class PayForceRazorpayTest {

    private static final String KEY_ID = 'rzp_test_throwaway';
    private static final String KEY_SECRET = 'throwaway-secret-value';
    private static final String ORDER_ID = 'order_TEST123';
    private static final String PAYMENT_ID = 'pay_TEST456';

    /** Answers by method + path, records every request, and can be told a path must never be called. */
    private class RouteMock implements HttpCalloutMock {
        Map<String, HttpResponse> routes = new Map<String, HttpResponse>();
        List<HttpRequest> requests = new List<HttpRequest>();

        RouteMock route(String methodAndPath, Integer status, String body) {
            HttpResponse response = new HttpResponse();
            response.setStatusCode(status);
            response.setBody(body);
            routes.put(methodAndPath, response);
            return this;
        }

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            String path = request.getEndpoint().substringAfter('callout:').substringAfter('/');
            String key = request.getMethod() + ' /' + path;
            if (!routes.containsKey(key)) {
                HttpResponse missing = new HttpResponse();
                missing.setStatusCode(404);
                missing.setBody('{"error":{"description":"No route for ' + key + '"}}');
                return missing;
            }
            return routes.get(key);
        }

        Integer callsTo(String methodAndPath) {
            Integer n = 0;
            for (HttpRequest r : requests) {
                String path = r.getEndpoint().substringAfter('callout:').substringAfter('/');
                if ((r.getMethod() + ' /' + path) == methodAndPath) {
                    n++;
                }
            }
            return n;
        }
    }

    private static Gateway_Connection__c razorpayGateway() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Razorpay');
        gateway.Publishable_Key__c = KEY_ID;
        gateway.Razorpay_Key_Secret__c = KEY_SECRET;
        update gateway;
        return [
            SELECT Id, Merchant__c, Gateway_Name__c, Named_Credential_API_Name__c,
                   Publishable_Key__c, Razorpay_Key_Secret__c
            FROM Gateway_Connection__c WHERE Id = :gateway.Id
        ];
    }

    private static String orderBody(Long amount, String currencyCode, String receipt) {
        return '{"id":"' + ORDER_ID + '","entity":"order","amount":' + amount + ',"currency":"' + currencyCode +
            '","receipt":"' + receipt + '","status":"paid"}';
    }

    private static String paymentBody(String orderId, Long amount, String currencyCode, String status, String method) {
        String extra = method == 'card' ? ',"card":{"type":"debit"}' : '';
        return '{"id":"' + PAYMENT_ID + '","entity":"payment","order_id":"' + orderId + '","amount":' + amount +
            ',"currency":"' + currencyCode + '","status":"' + status + '","method":"' + method + '"' + extra + '}';
    }

    private static String signature(String orderId, String paymentId) {
        return PayForceRazorpayAdapter.signatureFor(orderId, paymentId, KEY_SECRET);
    }

    // ------------------------------------------------------------------ amounts

    @IsTest
    static void amountsAreConvertedToTheCurrencysSmallestUnit() {
        Assert.areEqual(1050L, PayForceRazorpayAdapter.toMinorUnits(10.5, 'USD'));
        Assert.areEqual(1050L, PayForceRazorpayAdapter.toMinorUnits(10.5, 'inr'), 'The code is case-insensitive.');
        Assert.areEqual(100L, PayForceRazorpayAdapter.toMinorUnits(100, 'JPY'), 'JPY has no minor unit.');
        Assert.areEqual(1234L, PayForceRazorpayAdapter.toMinorUnits(1.234, 'KWD'), 'KWD has three decimals.');
        Assert.areEqual(1001L, PayForceRazorpayAdapter.toMinorUnits(10.005, 'USD'), 'Half-up to the cent.');
        Assert.areEqual(1000L, PayForceRazorpayAdapter.toMinorUnits(10, null), 'No currency means USD.');
        Assert.isNull(PayForceRazorpayAdapter.toMinorUnits(null, 'USD'));
    }

    // ------------------------------------------------------------------ signature

    @IsTest
    static void aSignatureMadeWithTheKeySecretIsAccepted() {
        Assert.isTrue(PayForceRazorpayAdapter.verifySignature(ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), KEY_SECRET));
        Assert.isTrue(
            PayForceRazorpayAdapter.verifySignature(ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID).toUpperCase(), KEY_SECRET),
            'Hex case does not matter.'
        );
    }

    @IsTest
    static void anyOtherSignatureIsRefused() {
        String good = signature(ORDER_ID, PAYMENT_ID);
        Assert.isFalse(PayForceRazorpayAdapter.verifySignature(ORDER_ID, PAYMENT_ID, 'deadbeef', KEY_SECRET));
        Assert.isFalse(PayForceRazorpayAdapter.verifySignature(ORDER_ID, 'pay_OTHER', good, KEY_SECRET), 'Bound to the payment id.');
        Assert.isFalse(PayForceRazorpayAdapter.verifySignature('order_OTHER', PAYMENT_ID, good, KEY_SECRET), 'Bound to the order id.');
        Assert.isFalse(PayForceRazorpayAdapter.verifySignature(ORDER_ID, PAYMENT_ID, good, 'a-different-secret'), 'Bound to the secret.');
        Assert.isFalse(PayForceRazorpayAdapter.verifySignature(ORDER_ID, PAYMENT_ID, '', KEY_SECRET));
        Assert.isFalse(PayForceRazorpayAdapter.verifySignature(ORDER_ID, PAYMENT_ID, good, null));
    }

    // ------------------------------------------------------------------ order

    @IsTest
    static void anOrderIsOpenedForTheLinksAmountAndCarriesItsReceipt() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock().route('POST /v1/orders', 200, '{"id":"' + ORDER_ID + '","status":"created"}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRazorpayAdapter.OrderResult result = PayForceRazorpayAdapter.createOrder(gateway, 25.5, 'usd', 'PL-0001');
        Test.stopTest();

        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Assert.areEqual(ORDER_ID, result.orderId);
        Assert.areEqual(KEY_ID, result.keyId);
        Assert.areEqual(2550L, result.amountMinor);
        Assert.areEqual('USD', result.currencyCode);

        HttpRequest sent = mock.requests[0];
        Assert.areEqual(
            'Basic ' + EncodingUtil.base64Encode(Blob.valueOf(KEY_ID + ':' + KEY_SECRET)),
            sent.getHeader('Authorization'),
            'Razorpay authenticates with HTTP Basic, Key ID : Key Secret.'
        );
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(sent.getBody());
        Assert.areEqual(2550, Integer.valueOf(body.get('amount')));
        Assert.areEqual('USD', body.get('currency'));
        Assert.areEqual('PL-0001', body.get('receipt'));
    }

    @IsTest
    static void aRefusedOrderComesBackWithRazorpaysOwnReason() {
        Gateway_Connection__c gateway = razorpayGateway();
        Test.setMock(HttpCalloutMock.class, new RouteMock().route(
            'POST /v1/orders', 400, '{"error":{"code":"BAD_REQUEST_ERROR","description":"Currency is not supported"}}'
        ));

        Test.startTest();
        PayForceRazorpayAdapter.OrderResult result = PayForceRazorpayAdapter.createOrder(gateway, 25, 'USD', 'PL-0001');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('Currency is not supported', result.errorMessage);
    }

    @IsTest
    static void rejectedKeysAreReportedAndMissingKeysNeverReachTheNetwork() {
        Gateway_Connection__c gateway = razorpayGateway();
        Test.setMock(HttpCalloutMock.class, new RouteMock().route('POST /v1/orders', 401, '{}'));
        Test.startTest();
        PayForceRazorpayAdapter.OrderResult rejected = PayForceRazorpayAdapter.createOrder(gateway, 25, 'USD', 'PL-1');
        Test.stopTest();
        Assert.isFalse(rejected.success);
        Assert.isTrue(rejected.errorMessage.contains('did not accept'), 'errorMessage=' + rejected.errorMessage);

        gateway.Razorpay_Key_Secret__c = null;
        RouteMock mock = new RouteMock();
        Test.setMock(HttpCalloutMock.class, mock);
        PayForceRazorpayAdapter.OrderResult missing = PayForceRazorpayAdapter.createOrder(gateway, 25, 'USD', 'PL-1');
        Assert.isFalse(missing.success);
        Assert.isTrue(mock.requests.isEmpty(), 'No secret, no callout.');
    }

    // ------------------------------------------------------------------ confirm

    @IsTest
    static void aCapturedPaymentOfThisLinksOrderIsAccepted() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', 'PL-0001'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody(ORDER_ID, 2550, 'USD', 'captured', 'card'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Assert.areEqual(PAYMENT_ID, result.transactionToken);
        Assert.areEqual('captured', result.responseCode);
        Assert.areEqual('Debit Card', result.paymentMethodLabel, 'The card type Razorpay reports decides the label.');
        Assert.areEqual(0, mock.callsTo('POST /v1/payments/' + PAYMENT_ID + '/capture'), 'Already captured - nothing to take.');
    }

    @IsTest
    static void aPaymentRazorpayOnlyHeldIsCapturedHere() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', 'PL-0001'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody(ORDER_ID, 2550, 'USD', 'authorized', 'upi'))
            .route('POST /v1/payments/' + PAYMENT_ID + '/capture', 200, paymentBody(ORDER_ID, 2550, 'USD', 'captured', 'upi'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Assert.areEqual('UPI', result.paymentMethodLabel);
        Assert.areEqual(1, mock.callsTo('POST /v1/payments/' + PAYMENT_ID + '/capture'));
        Map<String, Object> captureBody = (Map<String, Object>) JSON.deserializeUntyped(
            mock.requests[2].getBody()
        );
        Assert.areEqual(2550, Integer.valueOf(captureBody.get('amount')), 'The capture is for the link amount, not whatever the browser says.');
    }

    @IsTest
    static void aBadSignatureIsRefusedBeforeAnythingIsAskedOfRazorpay() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, 'not-a-real-signature', 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('SIGNATURE_MISMATCH', result.responseCode);
        Assert.isNull(result.transactionToken, 'Nothing here is a payment of this link.');
        Assert.isTrue(mock.requests.isEmpty());
    }

    @IsTest
    static void idsThatCouldAddAPathSegmentAreRefused() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, '../orders/x', 'whatever', 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(mock.requests.isEmpty());
    }

    @IsTest
    static void anOrderForAnotherAmountIsRefusedEvenWithAGenuineSignature() {
        Gateway_Connection__c gateway = razorpayGateway();
        // A real, signed, captured payment - but of a $1.00 order, presented against a $25.50 link.
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(100, 'USD', 'PL-0001'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody(ORDER_ID, 100, 'USD', 'captured', 'card'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('ORDER_MISMATCH', result.responseCode);
        Assert.isNull(result.transactionToken);
    }

    @IsTest
    static void anOrderOpenedForADifferentLinkIsRefused() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', 'PL-9999'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody(ORDER_ID, 2550, 'USD', 'captured', 'card'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('ORDER_MISMATCH', result.responseCode, 'Same amount, wrong link: the receipt says so.');
    }

    @IsTest
    static void aPaymentBelongingToAnotherOrderIsRefused() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', 'PL-0001'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody('order_SOMEONE_ELSES', 2550, 'USD', 'captured', 'card'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('ORDER_MISMATCH', result.responseCode);
    }

    @IsTest
    static void aPaymentRazorpayFailedIsAFailureCarryingItsReason() {
        Gateway_Connection__c gateway = razorpayGateway();
        String failed = '{"id":"' + PAYMENT_ID + '","order_id":"' + ORDER_ID + '","amount":2550,"currency":"USD",' +
            '"status":"failed","method":"card","error_description":"Your card was declined."}';
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', 'PL-0001'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, failed);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.confirm(
            gateway, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 25.5, 'USD', 'PL-0001'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('failed', result.responseCode);
        Assert.areEqual('Your card was declined.', result.errorMessage);
        Assert.areEqual(PAYMENT_ID, result.transactionToken, 'A payment Razorpay refused is still a payment of this link.');
    }

    // ------------------------------------------------------------------ refund, ping

    @IsTest
    static void aPartialRefundIsSentInTheSmallestUnit() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock().route(
            'POST /v1/payments/' + PAYMENT_ID + '/refund', 200, '{"id":"rfnd_TEST1","status":"processed","amount":1000}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.refund(gateway, PAYMENT_ID, 10, 'USD');
        Test.stopTest();

        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Assert.areEqual('rfnd_TEST1', result.transactionToken);
        Assert.areEqual('processed', result.responseCode);
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(mock.requests[0].getBody());
        Assert.areEqual(1000, Integer.valueOf(body.get('amount')));
    }

    @IsTest
    static void aRefundRazorpayRefusesIsAFailureWithItsReason() {
        Gateway_Connection__c gateway = razorpayGateway();
        Test.setMock(HttpCalloutMock.class, new RouteMock().route(
            'POST /v1/payments/' + PAYMENT_ID + '/refund', 400,
            '{"error":{"description":"The refund amount provided is greater than amount captured"}}'
        ));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceRazorpayAdapter.refund(gateway, PAYMENT_ID, 99, 'USD');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.contains('greater than amount captured'), result.errorMessage);
    }

    @IsTest
    static void theConnectionTestPassesOnA200AndFailsOnRejectedKeys() {
        Gateway_Connection__c gateway = razorpayGateway();
        Test.setMock(HttpCalloutMock.class, new RouteMock().route('GET /v1/payments?count=1', 200, '{"entity":"collection","items":[]}'));
        Test.startTest();
        Boolean passed = PayForceRazorpayAdapter.ping(gateway).success;
        Test.setMock(HttpCalloutMock.class, new RouteMock().route('GET /v1/payments?count=1', 401, '{}'));
        PayForceGatewayService.AuthResult rejected = PayForceRazorpayAdapter.ping(gateway);
        Test.stopTest();
        Assert.isTrue(passed);
        Assert.isFalse(rejected.success);
        Assert.isTrue(rejected.errorMessage.contains('did not accept'), 'errorMessage=' + rejected.errorMessage);
    }

    @IsTest
    static void paymentMethodsAreNamedInThisAppsOwnVocabulary() {
        Assert.areEqual('Credit Card', PayForceRazorpayAdapter.methodLabelFor(
            (Map<String, Object>) JSON.deserializeUntyped('{"method":"card","card":{"type":"credit"}}')
        ));
        Assert.areEqual('Net Banking', PayForceRazorpayAdapter.methodLabelFor(
            (Map<String, Object>) JSON.deserializeUntyped('{"method":"netbanking"}')
        ));
        Assert.areEqual('Wallet', PayForceRazorpayAdapter.methodLabelFor(
            (Map<String, Object>) JSON.deserializeUntyped('{"method":"wallet"}')
        ));
        Assert.areEqual('Pay Later', PayForceRazorpayAdapter.methodLabelFor(
            (Map<String, Object>) JSON.deserializeUntyped('{"method":"paylater"}')
        ));
        Assert.isNull(PayForceRazorpayAdapter.methodLabelFor(
            (Map<String, Object>) JSON.deserializeUntyped('{"method":"something_new"}')
        ));
    }

    // ------------------------------------------------------------------ service routing

    @IsTest
    static void theServiceRoutesOrderAndConfirmToRazorpayOnlyWhenItIsTheActiveGateway() {
        Gateway_Connection__c gateway = razorpayGateway();
        RouteMock mock = new RouteMock().route('POST /v1/orders', 200, '{"id":"' + ORDER_ID + '"}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRazorpayAdapter.OrderResult order = PayForceGatewayService.createRazorpayOrder(gateway.Merchant__c, 10, 'USD', 'PL-1');
        Test.stopTest();
        Assert.isTrue(order.success, 'errorMessage=' + order.errorMessage);

        // Another merchant on a different gateway is refused rather than quietly charged elsewhere.
        Merchant__c other = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(other, true, 'Other');
        try {
            PayForceGatewayService.createRazorpayOrder(other.Id, 10, 'USD', 'PL-1');
            Assert.fail('A merchant not on Razorpay must be refused.');
        } catch (PayForceGatewayService.GatewayException e) {
            Assert.isTrue(e.getMessage().contains('not connected to Razorpay'), e.getMessage());
        }
    }

    // ------------------------------------------------------------------ checkout controllers

    private class Fixture {
        Gateway_Connection__c gateway;
        Payment_Link__c link;
        String token;
    }

    private static Fixture linkOnRazorpay(Decimal amount) {
        Fixture f = new Fixture();
        f.gateway = razorpayGateway();
        Merchant__c merchant = [SELECT Id FROM Merchant__c WHERE Id = :f.gateway.Merchant__c];
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, amount);
        f.token = 'tok_razorpay_' + String.valueOf(Math.abs(Crypto.getRandomInteger()));
        f.link = PayForceTestDataFactory.link(request, f.token);
        return f;
    }

    private static Payment_Link__c reread(Id linkId) {
        return [SELECT Id, Name, Use_Count__c, Status__c FROM Payment_Link__c WHERE Id = :linkId];
    }

    @IsTest
    static void theCommunityCheckoutOpensAnOrderForTheLinksOwnAmount() {
        Fixture f = linkOnRazorpay(40);
        RouteMock mock = new RouteMock().route('POST /v1/orders', 200, '{"id":"' + ORDER_ID + '"}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRazorpayAdapter.OrderResult result = PayForceCheckoutController.prepareRazorpayCheckout(f.token);
        Test.stopTest();

        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Assert.areEqual(4000L, result.amountMinor, 'The amount is the link\'s, converted - the browser never supplies it.');
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(mock.requests[0].getBody());
        Assert.areEqual(reread(f.link.Id).Name, body.get('receipt'));
    }

    @IsTest
    static void aBadLinkNeverReachesRazorpay() {
        Fixture f = linkOnRazorpay(40);
        RouteMock mock = new RouteMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRazorpayAdapter.OrderResult blank = PayForceCheckoutController.prepareRazorpayCheckout('');
        PayForceRazorpayAdapter.OrderResult unknown = PayForceCheckoutController.prepareRazorpayCheckout('no-such-token');
        Test.stopTest();

        Assert.isFalse(blank.success);
        Assert.isFalse(unknown.success);
        Assert.isTrue(mock.requests.isEmpty());
    }

    @IsTest
    static void aVerifiedPaymentIsRecordedCapturedWithTheMethodUsedAndSpendsTheLink() {
        Fixture f = linkOnRazorpay(25.5);
        String receipt = reread(f.link.Id).Name;
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody(ORDER_ID, 2550, 'USD', 'captured', 'upi'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.confirmRazorpayPayment(
            f.token, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 'Pat Payer'
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Assert.isNotNull(result.paymentId);
        Payment__c stored = [
            SELECT Status__c, Amount__c, Payment_Method_Type__c, Gateway_Transaction_Token__c, Payer_Name__c,
                   Gateway_Connection__c
            FROM Payment__c WHERE Id = :result.paymentId
        ];
        Assert.areEqual('Captured', stored.Status__c);
        Assert.areEqual(25.5, stored.Amount__c.setScale(1));
        Assert.areEqual('UPI', stored.Payment_Method_Type__c);
        Assert.areEqual(PAYMENT_ID, stored.Gateway_Transaction_Token__c);
        Assert.areEqual('Pat Payer', stored.Payer_Name__c);
        Assert.areEqual(f.gateway.Id, stored.Gateway_Connection__c);
        Assert.areEqual(1, Integer.valueOf(reread(f.link.Id).Use_Count__c), 'The link is spent.');
    }

    @IsTest
    static void aForgedConfirmationRecordsNothingAndLeavesTheLinkUsable() {
        Fixture f = linkOnRazorpay(25.5);
        RouteMock mock = new RouteMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.confirmRazorpayPayment(
            f.token, ORDER_ID, PAYMENT_ID, 'forged', 'Pat Payer'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c WHERE Payment_Link__c = :f.link.Id], 'A forged request must not leave a row behind.');
        Assert.areEqual(0, Integer.valueOf(reread(f.link.Id).Use_Count__c));
        Assert.isTrue(mock.requests.isEmpty());
    }

    @IsTest
    static void aPaymentRazorpayRefusedIsRecordedFailedAndTheLinkStaysUsable() {
        Fixture f = linkOnRazorpay(25.5);
        String receipt = reread(f.link.Id).Name;
        String failed = '{"id":"' + PAYMENT_ID + '","order_id":"' + ORDER_ID + '","amount":2550,"currency":"USD",' +
            '"status":"failed","method":"card","error_description":"Your card was declined."}';
        Test.setMock(HttpCalloutMock.class, new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(2550, 'USD', receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, failed));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.confirmRazorpayPayment(
            f.token, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), null
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Payment__c stored = [SELECT Status__c, Gateway_Error_Message__c FROM Payment__c WHERE Payment_Link__c = :f.link.Id];
        Assert.areEqual('Failed', stored.Status__c);
        Assert.areEqual('Your card was declined.', stored.Gateway_Error_Message__c);
        Assert.areEqual(0, Integer.valueOf(reread(f.link.Id).Use_Count__c), 'A failed payment must not spend the link.');
    }

    @IsTest
    static void theGuestCheckoutOpensAnOrderAndRecordsAVerifiedPayment() {
        Fixture f = linkOnRazorpay(12);
        String receipt = reread(f.link.Id).Name;
        RouteMock mock = new RouteMock()
            .route('POST /v1/orders', 200, '{"id":"' + ORDER_ID + '"}')
            .route('GET /v1/orders/' + ORDER_ID, 200, orderBody(1200, 'USD', receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentBody(ORDER_ID, 1200, 'USD', 'captured', 'netbanking'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRazorpayAdapter.OrderResult order = PayForceCheckoutControllerGuest.prepareRazorpayCheckout(f.token);
        PayForceGatewayService.AuthResult result = PayForceCheckoutControllerGuest.confirmRazorpayPayment(
            f.token, ORDER_ID, PAYMENT_ID, signature(ORDER_ID, PAYMENT_ID), 'Guest Payer'
        );
        Test.stopTest();

        Assert.isTrue(order.success, 'errorMessage=' + order.errorMessage);
        Assert.areEqual(1200L, order.amountMinor);
        Assert.isTrue(result.success, 'errorMessage=' + result.errorMessage);
        Payment__c stored = [SELECT Status__c, Payment_Method_Type__c FROM Payment__c WHERE Id = :result.paymentId];
        Assert.areEqual('Captured', stored.Status__c);
        Assert.areEqual('Net Banking', stored.Payment_Method_Type__c);
    }
}
