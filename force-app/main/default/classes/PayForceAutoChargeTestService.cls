/**
 * PayForceAutoChargeTestService
 * ==============================
 * A Sandbox-only "run it right now" button for the two automated money-moving jobs in this org -
 * EMI Auto-Charge and Recurring Payment renewal - so an admin can watch a real Stripe test-mode
 * charge land and the matching Salesforce record update within a couple of minutes, instead of
 * waiting for the nightly batch or a real monthly/yearly billing date.
 *
 * DELIBERATELY SEPARATE FROM THE REAL JOBS - NOTHING BELOW CHANGES EXISTING BEHAVIOUR
 *   EMI: runEmiTestCharge calls PayForceEmiAutoChargeService.chargeDue directly - the exact method
 *   PayForceEmiAutoChargeBatch calls every night - so a passing test proves the real code path
 *   works, not a copy of it. PayForceEmiAutoChargeBatch/Service/Scheduler are untouched.
 *   Recurring: Stripe bills subscriptions on its own clock (minimum one day), so there is no
 *   Salesforce-side job to call early. Instead runRecurringTestCharge tells Stripe itself to renew
 *   the subscription right now, through a new, additive method on PayForceStripeSubscriptionAdapter
 *   (forceImmediateRenewal). Stripe then sends the same invoice.paid webhook it always would, and
 *   PayForceWebhookResourceGuest / PayForceRecurringWebhookEventHandler - unmodified - do the rest.
 *
 * WHY GATED ON THE GATEWAY'S ENVIRONMENT, NOT Organization.IsSandbox
 *   This org's own edition is never a literal Salesforce Sandbox, so gating on Organization.IsSandbox
 *   would block the tool everywhere it is actually meant to be used. What must never happen is firing
 *   a real charge against a Live Stripe key, so the gate checks Gateway_Connection__c.Environment__c
 *   on the record's own merchant instead - the same field the Config Hub's own Sandbox/Production
 *   toggle already writes.
 */
public with sharing class PayForceAutoChargeTestService {

    private static final String ENV_SANDBOX = 'Sandbox';

    /** What every test run reports back to the LWC. */
    public class TestResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String message;
    }

    /** One row in the "pick an EMI plan to test" list. */
    public class TestableEmiPlan {
        @AuraEnabled public Id id;
        @AuraEnabled public String label;
        @AuraEnabled public String recipientEmail;
        @AuraEnabled public Decimal nextAmount;
        @AuraEnabled public Date nextChargeDate;
    }

    /** One row in the "pick a recurring plan to test" list. */
    public class TestableRecurringPlan {
        @AuraEnabled public Id id;
        @AuraEnabled public String label;
        @AuraEnabled public String recipientEmail;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String frequency;
        @AuraEnabled public Date nextBillingDate;
    }

    /** Thrown whenever the target merchant's active gateway is not running in Stripe's test mode. */
    public class SandboxOnlyException extends Exception {
    }

    // ------------------------------------------------------------------ EMI auto-charge

    @AuraEnabled(cacheable=true)
    public static List<TestableEmiPlan> listTestableEmiPlans() {
        List<Payment_Request__c> requests = [
            SELECT Id, Name, Merchant__c, Recipient_Email__c, Next_Auto_Charge_Date__c,
                   EMI_Months__c, EMI_Monthly_Amount__c, EMI_Total_Payable__c, EMI_Instalments_Paid__c
            FROM Payment_Request__c
            WHERE Auto_Pay_EMI__c = true
                AND Stripe_Customer_Id__c != null
                AND Stripe_Payment_Method_Id__c != null
            ORDER BY LastModifiedDate DESC
            LIMIT 50
        ];

        Set<Id> merchantIds = new Set<Id>();
        for (Payment_Request__c request : requests) {
            merchantIds.add(request.Merchant__c);
        }
        Set<Id> sandboxMerchantIds = sandboxMerchantIds(merchantIds);

        List<TestableEmiPlan> out = new List<TestableEmiPlan>();
        for (Payment_Request__c request : requests) {
            if (!sandboxMerchantIds.contains(request.Merchant__c)) {
                continue;
            }
            PayForceEmiCalculator.Instalment next = nextUnpaidInstalment(request);
            if (next == null) {
                continue;
            }
            TestableEmiPlan plan = new TestableEmiPlan();
            plan.id = request.Id;
            plan.label = request.Name;
            plan.recipientEmail = request.Recipient_Email__c;
            plan.nextAmount = next.amount;
            plan.nextChargeDate = request.Next_Auto_Charge_Date__c;
            out.add(plan);
        }
        return out;
    }

    /** Charges the next unpaid instalment right now, exactly as the nightly batch would today. */
    @AuraEnabled
    public static TestResult runEmiTestCharge(Id paymentRequestId) {
        TestResult out = new TestResult();
        try {
            List<Payment_Request__c> requests = [
                SELECT Id, Merchant__c, Merchant__r.Default_Currency__c, Related_Record_Id__c,
                       EMI_Months__c, EMI_Monthly_Amount__c, EMI_Total_Payable__c, EMI_Instalments_Paid__c,
                       Stripe_Customer_Id__c, Stripe_Payment_Method_Id__c, Auto_Pay_EMI__c
                FROM Payment_Request__c
                WHERE Id = :paymentRequestId
                LIMIT 1
            ];
            if (requests.isEmpty()) {
                out.message = 'That EMI plan could not be found.';
                return out;
            }

            Payment_Request__c request = requests[0];
            if (request.Auto_Pay_EMI__c != true) {
                out.message = 'Auto Pay EMI is not turned on for this plan.';
                return out;
            }
            assertSandbox(request.Merchant__c);

            PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ request });

            Payment_Request__c after = [
                SELECT Auto_Charge_Error__c
                FROM Payment_Request__c
                WHERE Id = :paymentRequestId
            ];
            if (String.isNotBlank(after.Auto_Charge_Error__c)) {
                out.success = false;
                out.message = after.Auto_Charge_Error__c;
            } else {
                out.success = true;
                out.message = 'Stripe charged the card and Salesforce recorded it. Open this Payment '
                    + 'Request and its related Payments to confirm.';
            }
        } catch (SandboxOnlyException e) {
            out.message = e.getMessage();
        } catch (Exception e) {
            out.message = 'Could not run the test: ' + e.getMessage();
        }
        return out;
    }

    // ------------------------------------------------------------------ recurring payment

    @AuraEnabled(cacheable=true)
    public static List<TestableRecurringPlan> listTestableRecurringPlans() {
        List<Recurring_Payment__c> plans = [
            SELECT Id, Name, Merchant__c, Status__c, Frequency__c, Amount__c, Recipient_Email__c,
                   Next_Billing_Date__c, Stripe_Subscription_Id__c
            FROM Recurring_Payment__c
            WHERE Status__c = 'Active' AND Stripe_Subscription_Id__c != null
            ORDER BY LastModifiedDate DESC
            LIMIT 50
        ];

        Set<Id> merchantIds = new Set<Id>();
        for (Recurring_Payment__c plan : plans) {
            merchantIds.add(plan.Merchant__c);
        }
        Set<Id> sandboxMerchantIds = sandboxMerchantIds(merchantIds);

        List<TestableRecurringPlan> out = new List<TestableRecurringPlan>();
        for (Recurring_Payment__c plan : plans) {
            if (!sandboxMerchantIds.contains(plan.Merchant__c)) {
                continue;
            }
            TestableRecurringPlan item = new TestableRecurringPlan();
            item.id = plan.Id;
            item.label = plan.Name;
            item.recipientEmail = plan.Recipient_Email__c;
            item.amount = plan.Amount__c;
            item.frequency = plan.Frequency__c;
            item.nextBillingDate = plan.Next_Billing_Date__c;
            out.add(item);
        }
        return out;
    }

    /**
     * Bills this subscription's own full price right now, as a standalone invoice - see
     * PayForceStripeSubscriptionAdapter.chargeFullCycleNow's own header for why this charges a
     * one-off invoice at the plan's regular amount rather than resetting the billing cycle (which
     * only ever produced a proration for whatever sliver of time was left, not the full price).
     * The real invoice.paid webhook still does the Salesforce-side write, moments later.
     */
    @AuraEnabled
    public static TestResult runRecurringTestCharge(Id recurringPaymentId) {
        TestResult out = new TestResult();
        try {
            List<Recurring_Payment__c> plans = [
                SELECT Id, Merchant__c, Status__c, Stripe_Subscription_Id__c
                FROM Recurring_Payment__c
                WHERE Id = :recurringPaymentId
                LIMIT 1
            ];
            if (plans.isEmpty()) {
                out.message = 'That recurring plan could not be found.';
                return out;
            }

            Recurring_Payment__c plan = plans[0];
            if (plan.Status__c != 'Active' || String.isBlank(plan.Stripe_Subscription_Id__c)) {
                out.message = 'This plan is not an active Stripe subscription yet.';
                return out;
            }
            Gateway_Connection__c gateway = assertSandbox(plan.Merchant__c);

            PayForceStripeSubscriptionAdapter.InvoiceChargeResult result =
                PayForceStripeSubscriptionAdapter.chargeFullCycleNow(
                    gateway.Named_Credential_API_Name__c, plan.Stripe_Subscription_Id__c
                );

            if (result == null || result.success != true) {
                out.message = (result == null || String.isBlank(result.errorMessage))
                    ? 'Stripe did not confirm the charge.'
                    : result.errorMessage;
            } else {
                out.success = true;
                out.message = 'Stripe charged ' + result.currencyCode + ' ' + result.amount + ' against this '
                    + 'subscription\'s regular price. Give it a minute or two for the invoice.paid webhook, '
                    + 'then check this Recurring Payment and its related Payments to confirm.';
            }
        } catch (SandboxOnlyException e) {
            out.message = e.getMessage();
        } catch (Exception e) {
            out.message = 'Could not run the test: ' + e.getMessage();
        }
        return out;
    }

    // ------------------------------------------------------------------ shared

    /** Throws unless the merchant's active gateway is running in Stripe's Sandbox environment. */
    private static Gateway_Connection__c assertSandbox(Id merchantId) {
        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(merchantId);
        } catch (PayForceGatewayService.GatewayException e) {
            throw new SandboxOnlyException(e.getMessage());
        }
        if (gateway.Environment__c != ENV_SANDBOX) {
            throw new SandboxOnlyException(
                'This test tool only runs against a Sandbox gateway connection. This merchant\'s '
                    + 'gateway is set to ' + gateway.Environment__c + '.'
            );
        }
        return gateway;
    }

    /** One query, not one per merchant - which of the given merchants currently run on a Sandbox gateway. */
    private static Set<Id> sandboxMerchantIds(Set<Id> merchantIds) {
        Set<Id> out = new Set<Id>();
        if (merchantIds.isEmpty()) {
            return out;
        }
        for (Gateway_Connection__c gateway : [
            SELECT Merchant__c
            FROM Gateway_Connection__c
            WHERE Merchant__c IN :merchantIds AND Is_Active__c = true AND Environment__c = :ENV_SANDBOX
        ]) {
            out.add(gateway.Merchant__c);
        }
        return out;
    }

    /** Mirrors PayForceEmiAutoChargeService.nextUnpaidInstalment so the two never disagree. */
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
}
