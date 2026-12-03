/**
 * PayForceEmiAutoChargeBatch
 * ===========================
 * Finds every EMI plan due for an automatic charge today and hands them to
 * PayForceEmiAutoChargeService, a batch at a time. Runs daily via PayForceEmiAutoChargeScheduler.
 *
 * SCOPE SIZE IS 1, NOT THE DEFAULT 200
 *   Charging a request makes a callout and then writes a Payment__c in the same execute() - Apex
 *   refuses a callout once any DML has run earlier in the same transaction ("uncommitted work
 *   pending"). A scope of 1 makes every execute() its own transaction for exactly one request, so
 *   one plan's Payment__c insert can never block the next plan's callout. More transactions, but
 *   each one is trivial, and Batch Apex is exactly the tool built for many small transactions.
 */
public without sharing class PayForceEmiAutoChargeBatch implements Database.Batchable<SObject>, Database.AllowsCallouts {

    public Database.QueryLocator start(Database.BatchableContext context) {
        return Database.getQueryLocator([
            SELECT
                Id, Merchant__c, Merchant__r.Default_Currency__c, Related_Record_Id__c,
                EMI_Months__c, EMI_Monthly_Amount__c, EMI_Total_Payable__c, EMI_Instalments_Paid__c,
                Stripe_Customer_Id__c, Stripe_Payment_Method_Id__c
            FROM Payment_Request__c
            WHERE Auto_Pay_EMI__c = true
                AND Next_Auto_Charge_Date__c <= TODAY
                AND Stripe_Customer_Id__c != null
                AND Stripe_Payment_Method_Id__c != null
        ]);
    }

    public void execute(Database.BatchableContext context, List<Payment_Request__c> scope) {
        PayForceEmiAutoChargeService.chargeDue(scope);
    }

    public void finish(Database.BatchableContext context) {
        // Outcomes are already written per request inside PayForceEmiAutoChargeService.chargeDue -
        // Auto_Charge_Error__c on the record it happened to is the audit trail, so there is nothing
        // left to summarise here.
    }
}
