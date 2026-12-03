/**
 * PayForceEmiAutoChargeService
 * =============================
 * The one month later half of Auto Pay EMI. PayForceCheckoutController.confirmPayment saves a
 * card when the payer opts in; PayForceEmiAutoChargeBatch calls chargeDue on this class once a
 * day for every plan whose Next_Auto_Charge_Date__c has arrived, and this is where the actual
 * charge happens.
 *
 * WHY THIS IS NOT JUST MORE CODE IN PayForceCheckoutController
 *   Everything there runs as the Community payer, because a checkout IS the payer acting. This
 *   runs with nobody at the browser at all - Database.Batchable executes as whoever the batch was
 *   invoked by - so it earns its own class rather than pretending to be a checkout nobody visited.
 *
 * REUSED RATHER THAN RE-DERIVED
 *   The instalment schedule comes from PayForceEmiCalculator.schedule, the same call site
 *   confirmPayment uses, so a manual payment and an automatic one can never disagree about what is
 *   owed. The bookkeeping after a successful charge - spending the link, moving
 *   EMI_Instalments_Paid__c, flipping the request to Paid - is PayForceSettlementHandler.handle,
 *   the exact method the Community checkout already calls directly; there is exactly one
 *   definition of "what a settlement does" in this app, and this is the second caller of it, not
 *   a second implementation.
 *
 * WHY A DECLINE TURNS Auto_Pay_EMI__c OFF BUT A GATEWAY PROBLEM DOES NOT
 *   A card that Stripe refuses off-session - expired, declined, or one that insists on an
 *   interactive 3DS step nobody is present for - will refuse again tomorrow. Auto Pay EMI is
 *   turned off so the batch stops trying a card that will not work, and Auto_Charge_Error__c says
 *   why, so the payer knows to come back and pay by hand. A merchant's own gateway connection
 *   being unavailable is a different kind of failure - not the card's fault, and one that is often
 *   fixed within a day - so that plan is left switched on and is simply tried again tomorrow.
 */
public without sharing class PayForceEmiAutoChargeService {

    private static final String LINK_STATUS_ACTIVE = 'Active';
    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    private static final String PAYMENT_STATUS_AUTHORIZED = 'Authorized';
    private static final String CAPTURE_TYPE_AUTO = 'Auto';
    private static final String CAPTURE_TYPE_MANUAL = 'Manual';
    private static final String INITIATION_CHANNEL_EMI_AUTO_CHARGE = 'EMI Auto-Charge';
    private static final String PAYMENT_TYPE_GENERATE_LINK = 'Generate Link';
    private static final String PAYMENT_METHOD_TYPE_CREDIT_CARD = 'Credit Card';
    private static final String DEFAULT_CURRENCY_CODE = 'USD';
    private static final Integer RESPONSE_CODE_MAX_LENGTH = 50;
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 500; // Auto_Charge_Error__c
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255;

    private static Set<String> paymentCurrencyValues;

    /**
     * Charges the next unpaid instalment for every request handed in. Never throws - a request
     * this cannot charge is logged onto its own row and the rest still run.
     *
     * NOT SAFE TO CALL WITH MORE THAN ONE REQUEST THAT NEEDS A CALLOUT, IN ONE TRANSACTION
     *   Charging one request makes a callout, then an insert; Apex refuses a second callout once
     *   that DML has run. PayForceEmiAutoChargeBatch is the real caller and always hands this
     *   exactly one request per transaction (see its own header for why) - the List<> parameter
     *   exists so a test can call this directly without standing up a batch, not as an invitation
     *   to charge several plans' cards in a single execution context.
     */
    public static void chargeDue(List<Payment_Request__c> requests) {
        if (requests == null || requests.isEmpty()) {
            return;
        }

        Map<Id, Payment_Link__c> linkByRequest = latestActiveLinkByRequest(requests);
        List<Payment_Request__c> updates = new List<Payment_Request__c>();

        for (Payment_Request__c request : requests) {
            try {
                updates.add(chargeOne(request, linkByRequest.get(request.Id)));
            } catch (Exception e) {
                System.debug(
                    LoggingLevel.ERROR,
                    'PayForceEmiAutoChargeService could not charge request ' + request.Id +
                        ' - ' + e.getTypeName() + ': ' + e.getMessage() + ' at ' + e.getStackTraceString()
                );
                updates.add(errorUpdate(request.Id, false, 'Unexpected error: ' + e.getMessage()));
            }
        }

        if (!updates.isEmpty()) {
            for (Database.SaveResult result : Database.update(updates, false)) {
                if (!result.isSuccess()) {
                    System.debug(LoggingLevel.ERROR,
                        'PayForceEmiAutoChargeService could not record an outcome: ' + result.getErrors()[0].getMessage());
                }
            }
        }
    }

    /** One request's whole story: find what is owed, charge it, and say what happened. */
    private static Payment_Request__c chargeOne(Payment_Request__c request, Payment_Link__c link) {
        if (link == null) {
            // Left switched on: a plan with no active link is a data problem to fix, not a card
            // Auto Pay EMI should give up on.
            return errorUpdate(request.Id, true, 'No active payment link was found for this plan.');
        }

        PayForceEmiCalculator.Instalment next = nextUnpaidInstalment(request);
        if (next == null) {
            // Fully paid, or the plan's own figures no longer make sense. Either way, stop asking.
            return errorUpdate(request.Id, false, null);
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(request.Merchant__c);
        } catch (PayForceGatewayService.GatewayException e) {
            return errorUpdate(request.Id, true, e.getMessage());
        }

        String currencyCode = resolveCurrencyCode(request);
        String idempotencyScope = request.Id + ':' + next.instalmentNumber + ':' + System.today();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.chargeOffSession(
            gateway.Named_Credential_API_Name__c, request.Stripe_Customer_Id__c,
            request.Stripe_Payment_Method_Id__c, next.amount, currencyCode, idempotencyScope
        );
        PayForceAutoCapture.attempt(gateway, result);

        if (result == null || result.success != true) {
            // The card's own answer, not ours - Auto Pay EMI stops offering to retry it.
            String reason = (result == null || String.isBlank(result.errorMessage))
                ? 'Stripe declined the automatic charge.'
                : result.errorMessage;
            return errorUpdate(request.Id, false, reason);
        }

        Payment__c payment = writePayment(request, link, gateway, next.amount, currencyCode, result);

        Set<Integer> paidAfter = PayForceEmiCalculator.parsePaid(request.EMI_Instalments_Paid__c);
        paidAfter.add(next.instalmentNumber);
        Boolean finished = paidAfter.size() >= Integer.valueOf(request.EMI_Months__c);

        if (payment.Id != null) {
            try {
                PayForceSettlementHandler.handle(new List<PayForce_Settlement__e>{
                    new PayForce_Settlement__e(
                        Payment_Link_Id__c = link.Id,
                        Payment_Id__c = payment.Id,
                        Settled_Instalments__c = String.valueOf(next.instalmentNumber)
                    )
                });
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR,
                    'PayForceEmiAutoChargeService charged instalment ' + next.instalmentNumber +
                        ' for request ' + request.Id + ' but could not settle it: ' + e.getMessage());
            }
        }

        return new Payment_Request__c(
            Id = request.Id,
            Auto_Pay_EMI__c = !finished,
            Next_Auto_Charge_Date__c = finished ? null : Date.today().addMonths(1),
            Auto_Charge_Error__c = null
        );
    }

    /** Records the charge exactly as PayForceCheckoutController.persistOutcome would. */
    private static Payment__c writePayment(
        Payment_Request__c request, Payment_Link__c link, Gateway_Connection__c gateway,
        Decimal amount, String currencyCode, PayForceGatewayService.AuthResult result
    ) {
        // succeeded means PayForceAutoCapture took the money; anything else that still counts as
        // authorised (requires_capture) is a capture PayForceAutoCapture tried and could not.
        Boolean captured = 'succeeded'.equals(result.responseCode);

        Payment__c payment = new Payment__c(
            Status__c = captured ? PAYMENT_STATUS_CAPTURED : PAYMENT_STATUS_AUTHORIZED,
            Capture_Type__c = captured ? CAPTURE_TYPE_AUTO : CAPTURE_TYPE_MANUAL,
            Amount__c = amount,
            Merchant__c = request.Merchant__c,
            Gateway_Connection__c = gateway.Id,
            Initiation_Channel__c = INITIATION_CHANNEL_EMI_AUTO_CHARGE,
            Payment_Method_Type__c = PAYMENT_METHOD_TYPE_CREDIT_CARD,
            Processed_Date__c = System.now(),
            Payment_Type__c = PAYMENT_TYPE_GENERATE_LINK,
            Payment_Link__c = link.Id,
            Gateway_Transaction_Token__c = truncate(result.transactionToken, TRANSACTION_TOKEN_MAX_LENGTH),
            Related_Record_Id__c = request.Related_Record_Id__c
        );
        if (isSupportedPaymentCurrency(currencyCode)) {
            payment.Currency__c = currencyCode;
        }
        if (!captured && String.isNotBlank(result.autoCaptureError)) {
            payment.Gateway_Response_Code__c = truncate('AUTO_CAPTURE_FAILED', RESPONSE_CODE_MAX_LENGTH);
            payment.Gateway_Error_Message__c = result.autoCaptureError;
        }

        try {
            insert payment;
        } catch (Exception e) {
            // The card was genuinely charged - Stripe said so - so this is logged, not thrown, on
            // exactly the same reasoning as PayForceCheckoutController.persistOutcome.
            System.debug(LoggingLevel.ERROR,
                'PayForceEmiAutoChargeService could not record a charge already taken for request ' +
                    request.Id + ' - ' + e.getTypeName() + ': ' + e.getMessage());
        }
        return payment;
    }

    /** Every instalment the stored plan still owes, in order; the first one is what is due next. */
    private static PayForceEmiCalculator.Instalment nextUnpaidInstalment(Payment_Request__c request) {
        if (request.EMI_Months__c == null || request.EMI_Months__c <= 0) {
            return null;
        }
        for (PayForceEmiCalculator.Instalment instalment : PayForceEmiCalculator.schedule(
            Integer.valueOf(request.EMI_Months__c),
            request.EMI_Monthly_Amount__c,
            request.EMI_Total_Payable__c,
            PayForceEmiCalculator.parsePaid(request.EMI_Instalments_Paid__c)
        )) {
            if (instalment.paid != true) {
                return instalment;
            }
        }
        return null;
    }

    /** The most recently created active Payment_Link__c per request - see findLinkByToken's twin. */
    private static Map<Id, Payment_Link__c> latestActiveLinkByRequest(List<Payment_Request__c> requests) {
        Map<Id, Payment_Link__c> out = new Map<Id, Payment_Link__c>();
        for (Payment_Link__c link : [
            SELECT Id, Payment_Request__c
            FROM Payment_Link__c
            WHERE Payment_Request__c IN :requests AND Status__c = :LINK_STATUS_ACTIVE
            ORDER BY CreatedDate DESC
        ]) {
            // First one seen per request wins - the newest, thanks to the ORDER BY above.
            if (!out.containsKey(link.Payment_Request__c)) {
                out.put(link.Payment_Request__c, link);
            }
        }
        return out;
    }

    private static String resolveCurrencyCode(Payment_Request__c request) {
        String merchantCurrency = (request.Merchant__r == null) ? null : request.Merchant__r.Default_Currency__c;
        return String.isBlank(merchantCurrency) ? DEFAULT_CURRENCY_CODE : merchantCurrency.trim().toUpperCase();
    }

    private static Boolean isSupportedPaymentCurrency(String currencyCode) {
        if (String.isBlank(currencyCode)) {
            return false;
        }
        if (paymentCurrencyValues == null) {
            paymentCurrencyValues = new Set<String>();
            for (Schema.PicklistEntry entry : Payment__c.Currency__c.getDescribe().getPicklistValues()) {
                if (entry.isActive()) {
                    paymentCurrencyValues.add(entry.getValue());
                }
            }
        }
        return paymentCurrencyValues.contains(currencyCode);
    }

    /**
     * @param keepAutoPay false turns Auto Pay EMI off (a card decline, or nothing left to charge);
     *        true leaves it on for a retry tomorrow (an infrastructure problem, not the card's).
     * @param reason null clears Auto_Charge_Error__c - used when there is nothing left to explain.
     */
    private static Payment_Request__c errorUpdate(Id requestId, Boolean keepAutoPay, String reason) {
        return new Payment_Request__c(
            Id = requestId,
            Auto_Pay_EMI__c = keepAutoPay,
            Auto_Charge_Error__c = String.isBlank(reason) ? null : truncate(reason, ERROR_MESSAGE_MAX_LENGTH)
        );
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }
}
