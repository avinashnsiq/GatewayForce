/**
 * Tests for the Braintree integration: PayForceBraintreeAdapter (GraphQL calls), the webhook verifier and
 * handler, and the checkout's chip filter. Every Braintree call is answered by a mock - no test here talks
 * to Braintree, and no real key appears anywhere: the keys are throwaway strings.
 */
@IsTest
private class PayForceBraintreeTest {

    private static final String PUBLIC_KEY = 'testpublickey123';
    private static final String PRIVATE_KEY = 'testprivatekey456';

    /** Answers every callout with one canned body and records the last request. */
    private class GraphQlMock implements HttpCalloutMock {
        Integer status;
        String body;
        List<HttpRequest> requests = new List<HttpRequest>();

        GraphQlMock(Integer status, String body) {
            this.status = status;
            this.body = body;
        }

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            HttpResponse response = new HttpResponse();
            response.setStatusCode(status);
            response.setBody(body);
            return response;
        }
    }

    private static Gateway_Connection__c braintreeGateway() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Braintree');
        gateway.Publishable_Key__c = PUBLIC_KEY;
        gateway.Braintree_Private_Key__c = PRIVATE_KEY;
        update gateway;
        return [
            SELECT Id, Merchant__c, Gateway_Name__c, Named_Credential_API_Name__c,
                   Publishable_Key__c, Braintree_Private_Key__c
            FROM Gateway_Connection__c WHERE Id = :gateway.Id
        ];
    }

    private static String transactionBody(String mutation, String status, String currencyCode) {
        return '{"data":{"' + mutation + '":{"transaction":{"id":"dHJhbnNhY3Rpb25fYWJj","legacyId":"abc",' +
            '"status":"' + status + '","amount":{"value":"25.00","currencyIsoCode":"' + currencyCode + '"}}}}}';
    }

    // ------------------------------------------------------------------ client token

    @IsTest
    static void aClientTokenIsReturnedAndTheCallUsesBasicAuth() {
        Gateway_Connection__c gateway = braintreeGateway();
        GraphQlMock mock = new GraphQlMock(200, '{"data":{"createClientToken":{"clientToken":"tok_abc"}}}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceBraintreeAdapter.ClientTokenResult result = PayForceBraintreeAdapter.clientToken(gateway);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('tok_abc', result.clientToken);
        HttpRequest sent = mock.requests[0];
        Assert.areEqual(
            'Basic ' + EncodingUtil.base64Encode(Blob.valueOf(PUBLIC_KEY + ':' + PRIVATE_KEY)),
            sent.getHeader('Authorization'),
            'Braintree authenticates with HTTP Basic, public key : private key.'
        );
        Assert.areEqual('2019-01-01', sent.getHeader('Braintree-Version'));
        Assert.isTrue(sent.getEndpoint().endsWith('/graphql'));
    }

    @IsTest
    static void aRejectedKeyPairIsReportedAsSuch() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(401, '{}'));

        Test.startTest();
        PayForceBraintreeAdapter.ClientTokenResult result = PayForceBraintreeAdapter.clientToken(gateway);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.contains('did not accept'), result.errorMessage);
    }

    @IsTest
    static void missingKeysNeverReachTheNetwork() {
        Gateway_Connection__c gateway = braintreeGateway();
        gateway.Braintree_Private_Key__c = null;
        GraphQlMock mock = new GraphQlMock(200, '{}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceBraintreeAdapter.ClientTokenResult result = PayForceBraintreeAdapter.clientToken(gateway);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(mock.requests.isEmpty(), 'No keys, no callout.');
    }

    // ------------------------------------------------------------------ authorize, charge

    @IsTest
    static void anAuthorizedCardIsASuccessCarryingTheTransactionId() {
        Gateway_Connection__c gateway = braintreeGateway();
        GraphQlMock mock = new GraphQlMock(200, transactionBody('authorizePaymentMethod', 'AUTHORIZED', 'USD'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.authorize(gateway, 'fake-nonce', 25, 'USD');
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('AUTHORIZED', result.responseCode);
        Assert.areEqual('dHJhbnNhY3Rpb25fYWJj', result.transactionToken);
        Assert.isTrue(mock.requests[0].getBody().contains('"paymentMethodId":"fake-nonce"'));
        Assert.isTrue(mock.requests[0].getBody().contains('"amount":"25.00"'));
    }

    @IsTest
    static void aDeclinedCardIsAFailureNotAnException() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(200, transactionBody('authorizePaymentMethod', 'PROCESSOR_DECLINED', 'USD')));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.authorize(gateway, 'fake-nonce', 25, 'USD');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('PROCESSOR_DECLINED', result.responseCode);
        Assert.isTrue(result.errorMessage.contains('declined'), result.errorMessage);
    }

    @IsTest
    static void aSpentOrMalformedNonceComesBackAsARejection() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(200,
            '{"data":null,"errors":[{"message":"Unknown or expired single-use payment method."}]}'));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.authorize(gateway, 'used-nonce', 25, 'USD');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('REQUEST_REJECTED', result.responseCode);
        Assert.areEqual('Unknown or expired single-use payment method.', result.errorMessage);
    }

    @IsTest
    static void aChargeInTheWrongCurrencyIsRefusedAndUndone() {
        Gateway_Connection__c gateway = braintreeGateway();
        GraphQlMock mock = new GraphQlMock(200, transactionBody('authorizePaymentMethod', 'AUTHORIZED', 'EUR'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.authorize(gateway, 'fake-nonce', 25, 'USD');
        Test.stopTest();

        Assert.isFalse(result.success, 'EUR taken for a USD payment must never count as a success.');
        Assert.areEqual('CURRENCY_MISMATCH', result.responseCode);
        Assert.isTrue(mock.requests.size() >= 2, 'The wrong-currency hold is reversed straight away.');
        Assert.isTrue(mock.requests[1].getBody().contains('reverseTransaction'));
    }

    @IsTest
    static void aBankDebitIsAcceptedWhenItIsSettlementPending() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(200, transactionBody('chargePaymentMethod', 'SETTLEMENT_PENDING', 'USD')));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.charge(gateway, 'bank-nonce', 25, 'USD');
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('SETTLEMENT_PENDING', result.responseCode);
    }

    // ------------------------------------------------------------------ capture, refund, ping

    @IsTest
    static void aCaptureOfAHeldTransactionSucceeds() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(200,
            '{"data":{"captureTransaction":{"transaction":{"id":"dHJhbnNhY3Rpb25fYWJj","status":"SUBMITTED_FOR_SETTLEMENT"}}}}'));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.capture(gateway, 'dHJhbnNhY3Rpb25fYWJj');
        Test.stopTest();

        Assert.isTrue(result.success);
    }

    @IsTest
    static void aRefundReturnsTheRefundId() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(200,
            '{"data":{"refundTransaction":{"refund":{"id":"refund_1","status":"SUBMITTED_FOR_SETTLEMENT","amount":{"value":"5.00"}}}}}'));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.refund(gateway, 'dHJhbnNhY3Rpb25fYWJj', 5);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('refund_1', result.transactionToken);
    }

    /** Answers by what was asked: the refund is refused as unsettled, the amount query says $12, a reversal works. */
    private class UnsettledMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            String body = req.getBody();
            String reply = '{"data":{}}';
            if (body.contains('refundTransaction')) {
                reply = '{"errors":[{"message":"Cannot refund or reverse unless the transaction status is SETTLING or SETTLED."}],"data":{"refundTransaction":null}}';
            } else if (body.contains('Amount')) {
                reply = '{"data":{"node":{"amount":{"value":"12.00"}}}}';
            } else if (body.contains('reverseTransaction')) {
                reply = '{"data":{"reverseTransaction":{"reversal":{"id":"void_1","status":"VOIDED"}}}}';
            }
            HttpResponse res = new HttpResponse();
            res.setStatusCode(200);
            res.setBody(reply);
            return res;
        }
    }

    @IsTest
    static void aPartialRefundOfAnUnsettledTransactionSaysWhyAndChargesNothing() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new UnsettledMock());

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.refund(gateway, 'dHJhbnNhY3Rpb25fYWJj', 1);
        Test.stopTest();

        Assert.isFalse(result.success, 'A part of an unsettled payment cannot be returned, and must not become a full void.');
        Assert.areEqual(PayForceBraintreeAdapter.NOT_SETTLED_PARTIAL_MESSAGE, result.errorMessage);
    }

    @IsTest
    static void aFullRefundOfAnUnsettledTransactionIsVoided() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new UnsettledMock());

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.refund(gateway, 'dHJhbnNhY3Rpb25fYWJj', 12);
        Test.stopTest();

        Assert.isTrue(result.success, 'The whole amount can be returned before settlement by cancelling the payment.');
        Assert.areEqual('void_1', result.transactionToken);
    }

    @IsTest
    static void pingAnswersPongForAValidKeyPair() {
        Gateway_Connection__c gateway = braintreeGateway();
        Test.setMock(HttpCalloutMock.class, new GraphQlMock(200, '{"data":{"ping":"pong"}}'));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceBraintreeAdapter.ping(gateway);
        Test.stopTest();

        Assert.isTrue(result.success);
    }

    @IsTest
    static void aTransactionIdIsTheBase64OfItsLegacyId() {
        Assert.areEqual(
            EncodingUtil.base64Encode(Blob.valueOf('transaction_kbj6mh')),
            PayForceBraintreeAdapter.graphQlIdFor('kbj6mh')
        );
        Assert.isNull(PayForceBraintreeAdapter.graphQlIdFor(null));
    }

    // ------------------------------------------------------------------ checkout chips

    @IsTest
    static void onlyCardsAndAchSurviveOnBraintree() {
        List<String> kept = PayForceBraintreeAdapter.supportedMethodsOf(
            new List<String>{ 'Credit Card', 'Apple Pay', 'Debit Card', 'UPI', 'ACH', 'PayPal' }
        );
        Assert.areEqual(new List<String>{ 'Credit Card', 'Debit Card', 'ACH' }, kept);
        Assert.isTrue(PayForceBraintreeAdapter.supportedMethodsOf(null).isEmpty());
    }

    // ------------------------------------------------------------------ webhook verifier

    private static String notificationXml(String kind, String legacyId, String status) {
        return '<notification><timestamp type="datetime">2026-10-05T10:00:00Z</timestamp><kind>' + kind + '</kind>' +
            '<subject><transaction><id>' + legacyId + '</id><status>' + status + '</status><amount>25.00</amount>' +
            '<payment-instrument-type>us_bank_account</payment-instrument-type></transaction></subject></notification>';
    }

    private static String signedForm(String xml, String privateKey) {
        String payload = EncodingUtil.base64Encode(Blob.valueOf(xml)) + '\n';
        String signature = PUBLIC_KEY + '|' + PayForceBraintreeWebhookVerifier.hmacHex(privateKey, payload);
        return 'bt_signature=' + EncodingUtil.urlEncode(signature, 'UTF-8') +
            '&bt_payload=' + EncodingUtil.urlEncode(payload, 'UTF-8');
    }

    @IsTest
    static void aCorrectlySignedSettlementIsTrustedAndRebuilt() {
        Gateway_Connection__c gateway = braintreeGateway();

        PayForceWebhookVerification verdict = new PayForceBraintreeWebhookVerifier().verify(
            null, null, signedForm(notificationXml('transaction_settled', 'abc', 'settled'), PRIVATE_KEY)
        );

        Assert.isTrue(verdict.trusted, 'Not trusted: ' + verdict.reason);
        Map<String, Object> rebuilt = (Map<String, Object>) JSON.deserializeUntyped(verdict.body);
        Assert.areEqual('transaction_settled', rebuilt.get('eventType'));
        Assert.areEqual(String.valueOf(gateway.Merchant__c), rebuilt.get('merchantId'));
        Map<String, Object> txn = (Map<String, Object>) rebuilt.get('transaction');
        Assert.areEqual('abc', txn.get('transId'));
        Assert.areEqual(PayForceBraintreeAdapter.graphQlIdFor('abc'), txn.get('graphQlId'));
        Assert.areEqual('settled', txn.get('status'));
    }

    @IsTest
    static void aDeliveryWithTheWrongSignatureIsRefused() {
        braintreeGateway();

        PayForceWebhookVerification verdict = new PayForceBraintreeWebhookVerifier().verify(
            null, null, signedForm(notificationXml('transaction_settled', 'abc', 'settled'), 'some-other-private-key')
        );

        Assert.isFalse(verdict.trusted);
        Assert.isFalse(verdict.acknowledge == true, 'A forgery is refused, not quietly acknowledged.');
    }

    @IsTest
    static void aBodyWithNoSignatureIsRefused() {
        braintreeGateway();
        Assert.isFalse(new PayForceBraintreeWebhookVerifier().verify(null, null, 'nothing=here').trusted);
        Assert.isFalse(new PayForceBraintreeWebhookVerifier().verify(null, null, null).trusted);
    }

    @IsTest
    static void aGenuineNonTransactionNotificationIsDroppedQuietly() {
        braintreeGateway();

        PayForceWebhookVerification verdict = new PayForceBraintreeWebhookVerifier().verify(
            null, null, signedForm('<notification><kind>check</kind></notification>', PRIVATE_KEY)
        );

        Assert.isFalse(verdict.trusted);
        Assert.isTrue(verdict.acknowledge == true, 'Real but not ours to act on: acknowledged so Braintree stops retrying.');
    }

    @IsTest
    static void theUrlSaveChallengeIsAnsweredWithTheKeyPairsHmac() {
        braintreeGateway();

        String answer = PayForceBraintreeWebhookVerifier.challengeResponse('abc123');

        Assert.areEqual(PUBLIC_KEY + '|' + PayForceBraintreeWebhookVerifier.hmacHex(PRIVATE_KEY, 'abc123'), answer);
        Assert.isNull(PayForceBraintreeWebhookVerifier.challengeResponse(null));
    }

    // ------------------------------------------------------------------ webhook handler

    @IsTest
    static void settlementStatusesMapToPaymentStatuses() {
        Assert.areEqual('Captured', PayForceBraintreeWebhookHandler.paymentStatusFor('settled'));
        Assert.areEqual('Failed', PayForceBraintreeWebhookHandler.paymentStatusFor('settlement_declined'));
        Assert.areEqual('Voided', PayForceBraintreeWebhookHandler.paymentStatusFor('voided'));
        Assert.isNull(PayForceBraintreeWebhookHandler.paymentStatusFor('settling'), 'Still in flight: leave the payment alone.');
        Assert.isNull(PayForceBraintreeWebhookHandler.paymentStatusFor(null));
    }
}
