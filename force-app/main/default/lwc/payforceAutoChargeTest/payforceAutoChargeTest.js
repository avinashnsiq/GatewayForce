import { LightningElement } from 'lwc';
import listTestableEmiPlans from '@salesforce/apex/PayForceAutoChargeTestService.listTestableEmiPlans';
import runEmiTestCharge from '@salesforce/apex/PayForceAutoChargeTestService.runEmiTestCharge';
import listTestableRecurringPlans from '@salesforce/apex/PayForceAutoChargeTestService.listTestableRecurringPlans';
import runRecurringTestCharge from '@salesforce/apex/PayForceAutoChargeTestService.runRecurringTestCharge';

/**
 * A Sandbox-only "run it now" panel for the two automated charge jobs (EMI Auto-Charge and
 * Recurring Payment renewal), so an admin can verify auto-deduct actually works and updates
 * Salesforce, without waiting for the nightly batch or a real billing date. Every list here is
 * already filtered server-side to Sandbox-gateway merchants only - see PayForceAutoChargeTestService.
 */
export default class PayforceAutoChargeTest extends LightningElement {
    emiPlans = [];
    emiSelectedId = '';
    emiBusy = false;
    emiResult;

    recurringPlans = [];
    recurringSelectedId = '';
    recurringBusy = false;
    recurringResult;

    connectedCallback() {
        this.loadEmiPlans();
        this.loadRecurringPlans();
    }

    loadEmiPlans() {
        listTestableEmiPlans()
            .then((data) => {
                this.emiPlans = (data || []).map((plan) => ({
                    ...plan,
                    optionLabel:
                        plan.label + ' - ' + (plan.recipientEmail || 'no email') +
                        ' - next ' + (plan.nextAmount != null ? plan.nextAmount : '?')
                }));
                if (!this.emiSelectedId && this.emiPlans.length) {
                    this.emiSelectedId = this.emiPlans[0].id;
                }
            })
            .catch((error) => {
                this.emiPlans = [];
                this.emiResult = { success: false, message: this.messageOf(error) };
            });
    }

    loadRecurringPlans() {
        listTestableRecurringPlans()
            .then((data) => {
                this.recurringPlans = (data || []).map((plan) => ({
                    ...plan,
                    optionLabel:
                        plan.label + ' - ' + (plan.recipientEmail || 'no email') +
                        ' - ' + (plan.frequency || '')
                }));
                if (!this.recurringSelectedId && this.recurringPlans.length) {
                    this.recurringSelectedId = this.recurringPlans[0].id;
                }
            })
            .catch((error) => {
                this.recurringPlans = [];
                this.recurringResult = { success: false, message: this.messageOf(error) };
            });
    }

    get hasEmiPlans() {
        return this.emiPlans.length > 0;
    }

    get hasRecurringPlans() {
        return this.recurringPlans.length > 0;
    }

    get cannotRunEmi() {
        return this.emiBusy || !this.emiSelectedId;
    }

    get cannotRunRecurring() {
        return this.recurringBusy || !this.recurringSelectedId;
    }

    get emiRunLabel() {
        return this.emiBusy ? 'Charging now...' : 'Run EMI test now';
    }

    get recurringRunLabel() {
        return this.recurringBusy ? 'Renewing now...' : 'Run recurring test now';
    }

    get emiResultClass() {
        return this.resultClass(this.emiResult);
    }

    get recurringResultClass() {
        return this.resultClass(this.recurringResult);
    }

    resultClass(result) {
        if (!result) {
            return '';
        }
        return result.success ? 'pf-act-result pf-act-ok' : 'pf-act-result pf-act-error';
    }

    handleEmiChange(event) {
        this.emiSelectedId = event.detail.value;
    }

    handleRecurringChange(event) {
        this.recurringSelectedId = event.detail.value;
    }

    handleRunEmi() {
        if (this.cannotRunEmi) {
            return;
        }
        this.emiBusy = true;
        this.emiResult = null;
        runEmiTestCharge({ paymentRequestId: this.emiSelectedId })
            .then((result) => {
                this.emiResult = result;
                this.loadEmiPlans();
            })
            .catch((error) => {
                this.emiResult = { success: false, message: this.messageOf(error) };
            })
            .finally(() => {
                this.emiBusy = false;
            });
    }

    handleRunRecurring() {
        if (this.cannotRunRecurring) {
            return;
        }
        this.recurringBusy = true;
        this.recurringResult = null;
        runRecurringTestCharge({ recurringPaymentId: this.recurringSelectedId })
            .then((result) => {
                this.recurringResult = result;
            })
            .catch((error) => {
                this.recurringResult = { success: false, message: this.messageOf(error) };
            })
            .finally(() => {
                this.recurringBusy = false;
            });
    }

    messageOf(error) {
        return (error && error.body && error.body.message) || 'Something went wrong running the test.';
    }
}
