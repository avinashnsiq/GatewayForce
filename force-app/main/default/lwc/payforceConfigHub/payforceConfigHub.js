import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getMerchants from '@salesforce/apex/PayForceConfigController.getMerchants';
import getSetupState from '@salesforce/apex/PayForceConfigController.getSetupState';
import getGateways from '@salesforce/apex/PayForceConfigController.getGateways';
import getSiteConfigurations from '@salesforce/apex/PayForceConfigController.getSiteConfigurations';
import getPaymentMethods from '@salesforce/apex/PayForceConfigController.getPaymentMethods';
import getPaymentTypes from '@salesforce/apex/PayForcePaymentTypeController.getPaymentTypes';
import setPaymentTypeEnabled from '@salesforce/apex/PayForcePaymentTypeController.setPaymentTypeEnabled';
import getObjectMappings from '@salesforce/apex/PayForceConfigController.getObjectMappings';
import activateGateway from '@salesforce/apex/PayForceConfigController.activateGateway';
import testConnection from '@salesforce/apex/PayForceConfigController.testConnection';
import saveGatewayConnection from '@salesforce/apex/PayForceConfigController.saveGatewayConnection';
import saveSiteConfiguration2 from '@salesforce/apex/PayForceConfigController.saveSiteConfiguration2';
import setMethodEnabled from '@salesforce/apex/PayForceConfigController.setMethodEnabled';
import saveMerchantProfile from '@salesforce/apex/PayForceConfigController.saveMerchantProfile';
import getCurrencyOptions from '@salesforce/apex/PayForceConfigController.getCurrencyOptions';
import getPermissionSets from '@salesforce/apex/PayForceRolesController.getPermissionSets';
import getAssignments from '@salesforce/apex/PayForceRolesController.getAssignments';
import getAssignableUsers from '@salesforce/apex/PayForceRolesController.getAssignableUsers';
import assignUser from '@salesforce/apex/PayForceRolesController.assign';
import unassignUser from '@salesforce/apex/PayForceRolesController.unassign';
import getPortalDesign from '@salesforce/apex/PayForcePortalDesignController.getPortalDesign';
import getThemePresets from '@salesforce/apex/PayForcePortalDesignController.getThemePresets';
import savePortalDesign from '@salesforce/apex/PayForcePortalDesignController.savePortalDesign';
import resetPortalDesign from '@salesforce/apex/PayForcePortalDesignController.resetPortalDesign';
import getMappings from '@salesforce/apex/PayForceObjectMappingService.getMappings';
import getObjectOptions from '@salesforce/apex/PayForceObjectMappingService.getObjectOptions';
import getAmountFields from '@salesforce/apex/PayForceObjectMappingService.getAmountFields';
import getEmailFields from '@salesforce/apex/PayForceObjectMappingService.getEmailFields';
import saveMappingWithLinkValidity from '@salesforce/apex/PayForceObjectMappingService.saveMappingWithLinkValidity';
import deleteMapping from '@salesforce/apex/PayForceObjectMappingService.deleteMapping';
import enableMapping from '@salesforce/apex/PayForceObjectMappingService.enableMapping';
import getWebhookUrl from '@salesforce/apex/PayForceConfigController.getWebhookUrl';
import getCredentialStatus from '@salesforce/apex/PayForceCredentialService.getCredentialStatus';
import saveCredentials from '@salesforce/apex/PayForceCredentialService.saveCredentials';
import revealStoredCredentials from '@salesforce/apex/PayForceCredentialService.revealStoredCredentials';
import clearCredentials from '@salesforce/apex/PayForceCredentialService.clearCredentials';
import PAYPAL_LOGO from '@salesforce/resourceUrl/paypal';
import AUTHORIZE_LOGO from '@salesforce/resourceUrl/authorize';
import STRIPE_LOGO from '@salesforce/resourceUrl/stripe';
import RAZORPAY_LOGO from '@salesforce/resourceUrl/razorpay';
import ADYEN_LOGO from '@salesforce/resourceUrl/adyen';
import SQUARE_LOGO from '@salesforce/resourceUrl/square';

/**
 * GatewayConnectionTriggerHandler.ERROR_STATUS_NOT_READY, verbatim - matched, not duplicated by
 * intent. handleSaveGateway checks a caught activation failure against this to tell "not tested
 * yet" (an ordinary, expected state to read as a plain notice) apart from a genuine error.
 */
const NOT_TESTED_MESSAGE = 'Activate this connection only after its status is Tested or Active.';

/** What a stored key slot displays in place of the key itself; see credentialSlots. */
const SECRET_MASK_CHAR = '•';
const SECRET_MASK = SECRET_MASK_CHAR.repeat(12);

/*
 * this.error doubles as a validation guard in a couple of places - the admin just needs to fill
 * something in, nothing actually went wrong. Those read as a warning toast; every other error
 * (a caught exception, a gateway that rejected the call) reads as an error toast.
 */
const WARNING_MESSAGES = new Set([
    'Save the connection before testing it.',
    'Please choose an image file (PNG, JPG, SVG or WEBP).'
]);

const TOAST_TITLES = {
    success: 'Success',
    error: 'Something went wrong',
    warning: 'Heads up'
};

/*
 * The twelve steps and three groups are the prototype's, verbatim. `flag` names the SetupState
 * boolean that proves a step is genuinely done; a null flag means the platform has no way to know,
 * so the step never claims completion it cannot evidence.
 */
const STEPS = [
    { id: 'gateway', title: 'Payment Gateway', sub: 'Connect a processor', flag: 'gatewayConfigured' },
    { id: 'site', title: 'Site Configuration', sub: 'Define your storefront', flag: 'siteConfigured' },
    { id: 'permissions', title: 'Profiles & Permissions', sub: 'Assign guest users', flag: 'permissionsConfigured' },
    { id: 'methods', title: 'Payment Methods', sub: 'Choose accepted types', flag: 'methodsConfigured' },
    { id: 'component', title: 'Payment Component', sub: 'Deploy to record page', flag: 'componentDeployed' },
    { id: 'checkout', title: 'Checkout Preview', sub: 'Customer experience', flag: null },
    { id: 'testpayment', title: 'Test Payment', sub: 'Simulate a charge', flag: 'testPaymentDone' },
    { id: 'transaction', title: 'Transaction Record', sub: 'Review captured data', flag: 'testPaymentDone' },
    { id: 'raiseissue', title: 'Raise Issue', sub: 'Report a problem', flag: null },
    { id: 'reports', title: 'Reports & Analytics', sub: 'Review performance', flag: 'testPaymentDone' },
    { id: 'golive', title: 'Go Live', sub: 'Launch to production', flag: 'isLive' },
    { id: 'portaldesign', title: 'Portal Design', sub: 'Customize appearance & branding', flag: null }
];
 
const GROUPS = [
    { id: 'admin', label: 'Admin Gateway Settings', sub: 'Backend setup in Salesforce', icon: 'shield', steps: [0, 1, 2, 3] },
    { id: 'community', label: 'Component Object Mapping', sub: 'Wire payments to your records', icon: 'users', steps: [4, 5, 6, 7, 8, 9, 10] },
    { id: 'portaldesign', label: 'Portal Design', sub: 'Customize appearance & branding', icon: 'palette', steps: [11] }
];

const EYEBROW_ICON = 'sliders';

/* The one group that keeps the step rail beside its card. */
const RAILED_GROUP = 'admin';

/* Fallback for a roster avatar when the server did not supply initials. */
function initialsOf(name) {
    const parts = String(name || '').trim().split(/\s+/).filter(Boolean);
    if (!parts.length) {
        return '?';
    }
    const first = parts[0][0];
    const last = parts.length > 1 ? parts[parts.length - 1][0] : '';
    return (first + last).toUpperCase();
}

/* Where the last visit left off, so a reload does not throw the admin back to the first section. */
const SECTION_KEY = 'gatewayforce.confighub.section';

function remembered(key) {
    try {
        return window.localStorage.getItem(key);
    } catch (e) {
        return null;
    }
}

function remember(key, value) {
    try {
        window.localStorage.setItem(key, String(value));
    } catch (e) {
        // Private browsing, a full quota, a policy. Losing the memory is not worth an error.
    }
}

/* The permission set the guided setup grants. Guest payers need nothing: the link token is their
   credential, so this is only for the internal team. */
/* Where the picker starts. Every other set on the rail is reachable; this is only the one shown
   first. */
const DEFAULT_PERM_SET = 'PayForce_Full_Access';

/*
 * The payment link expiration choices a mapping offers, in days. Must match
 * PayForceObjectMappingService.LINK_VALIDITY_CHOICES, which refuses anything else on save.
 */
const LINK_VALIDITY_CHOICES = [1, 3, 7, 14, 30, 60, 90];
const DEFAULT_LINK_VALID_DAYS = '7';

/* The sets the guided setup puts on the rail. The org carries others - Payment Link Creator, Read
   Only, Read Write, EMI, Payment Type, Recurring Payments - but those are grants an admin makes
   case by case once the app is running, not decisions this step is asking for. Listing all eleven
   turned one step of a setup wizard into a directory of things nobody was being asked about. The
   unfiltered list is still in the Roles view, which reads the same Apex. */
const HUB_PERM_SETS = new Set([
    'PayForce_Admin_User',
    'PayForce_Community_User',
    'PayForce_Full_Access',
    'PayForce_Guest_User',
    'PayForce_Standard_User'
]);

export default class PayforceConfigHub extends LightningElement {
    merchantId;
    stepIndex = 0;
    activeGroup = 'admin';

    merchants = [];
    presets = [];
    design;
    _error;
    _notice;
    busy = false;
    stateLoaded = false;

    _wiredState;
    _wiredMerchants;
    _wiredGateways;
    /* Merchant whose saved gateway has already been adopted; see adoptSavedGateway. */
    _adoptedFor;
    _wiredSites;
    _wiredMethods;
    _wiredPaymentTypes;
    _wiredMappings;
    _wiredDesign;
    _wiredPermSets;
    _wiredAssigned;
    _wiredAvailable;

    /*
     * error/notice stay as the single source of truth every handler already sets - see run() and
     * every catch block below - but the display moved off the page and onto a toast, so setting
     * either one now also raises it. Clearing them (both go through here on every undefined reset)
     * stays silent.
     */
    get error() {
        return this._error;
    }

    set error(value) {
        this._error = value;
        if (value) {
            this.notify(WARNING_MESSAGES.has(value) ? 'warning' : 'error', value);
        }
    }

    get notice() {
        return this._notice;
    }

    set notice(value) {
        this._notice = value;
        if (value) {
            this.notify('success', value);
        }
    }

    notify(variant, message) {
        const toast = this.template.querySelector('c-payforce-toast');
        if (toast) {
            toast.show({
                title: TOAST_TITLES[variant],
                message,
                variant
            });
        }
    }

    /*
     * Come back to the section the admin left open.
     *
     * Validated against SECTION_ORDER before use: a remembered id from a build that named its
     * sections differently would leave the page with nothing open and the stepper pointing at
     * a section that is not there.
     */
    connectedCallback() {
        const saved = remembered(SECTION_KEY);
        if (saved && this.SECTION_ORDER.indexOf(saved) >= 0) {
            this.openSection = saved;
            this.userChoseSection = true;
        }
    }

    @wire(getMerchants)
    wiredMerchants(result) {
        this._wiredMerchants = result;
        const { data, error } = result;
        if (data) {
            this.merchants = data;
            /*
             * There is no merchant picker on screen. Everything in the hub is still scoped to a
             * merchant, so the first one stands in for the whole org; this is the line to change
             * if the app ever needs to configure more than one.
             */
            if (!this.merchantId && data.length) {
                this.merchantId = data[0].id;
            }
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    @wire(getSetupState, { merchantId: '$merchantId' })
    wiredState(result) {
        this._wiredState = result;
        if (result.data || result.error) {
            this.stateLoaded = true;
        }
        if (result.error) {
            this.error = this.readError(result.error);
        }
    }

    @wire(getGateways, { merchantId: '$merchantId' })
    wiredGateways(result) {
        this._wiredGateways = result;
        this.adoptSavedGateway();
    }

    /**
     * Treat whatever is already connected as the current selection.
     *
     * selectedGateway starts empty, and empty is what makes the seven-tile chooser show. Without
     * this, a merchant with a working Stripe connection lands on the chooser on every visit and
     * the section flatly contradicts its own header.
     *
     * Keyed on the merchant rather than a plain once-only flag, so switching merchant adopts that
     * merchant's connection instead of leaving the previous one selected.
     */
    adoptSavedGateway() {
        if (!this.merchantId || this._adoptedFor === this.merchantId) {
            return;
        }
        const rows = this._wiredGateways?.data || [];
        if (!rows.length) {
            return;
        }
        const c = rows.find((g) => g.isActive) || rows[0];
        this.selectedGateway = c.gatewayName;
        this.gatewayEnv = c.environment || 'Sandbox';
        this.editingGateway = false;
        this._adoptedFor = this.merchantId;
    }

    @wire(getSiteConfigurations, { merchantId: '$merchantId' })
    wiredSites(result) {
        this._wiredSites = result;
    }

    /* The currency list comes from the picklist, so adding one there adds it here. */
    currencyChoices = [];

    @wire(getCurrencyOptions)
    wiredCurrencies({ data }) {
        if (data) {
            this.currencyChoices = data;
        }
    }

    @wire(getPaymentMethods, { merchantId: '$merchantId' })
    wiredMethods(result) {
        this._wiredMethods = result;
    }

    @wire(getPaymentTypes, { merchantId: '$merchantId' })
    wiredPaymentTypes(result) {
        this._wiredPaymentTypes = result;
    }

    @wire(getObjectMappings)
    wiredMappings(result) {
        this._wiredMappings = result;
    }

    /*
     * Which set the two lists below describe. Reactive on purpose: choosing another set has to
     * re-read both sides, because "assigned" and "available" only mean anything against one set.
     */
    selectedPermSet = DEFAULT_PERM_SET;

    @wire(getPermissionSets)
    wiredPermSets(result) {
        this._wiredPermSets = result;
    }

    @wire(getAssignments, { permissionSetName: '$selectedPermSet' })
    wiredAssigned(result) {
        this._wiredAssigned = result;
    }

    @wire(getAssignableUsers, { searchTerm: '', permissionSetName: '$selectedPermSet' })
    wiredAvailable(result) {
        this._wiredAvailable = result;
    }

    @wire(getPortalDesign, { merchantId: '$merchantId' })
    wiredDesign(result) {
        this._wiredDesign = result;
        if (result.data) {
            this.design = { ...result.data };
            this.adoptSavedOrder(result.data);
        } else if (result.error) {
            this.error = this.readError(result.error);
        }
    }

    @wire(getThemePresets)
    wiredPresets({ data }) {
        if (data) {
            this.presets = data;
        }
    }

    // ------------------------------------------------------------------ model

    get isLoading() {
        return !this.stateLoaded;
    }

    // ---------------------------------------------------------------- the page as sections

    /*
     * Exactly one section is on the page at a time, and the strip along the top is what changes
     * it. There is deliberately no closed state: the selected section IS the page, so a null here
     * would leave the admin looking at the strip and nothing else.
     */
    openSection = 'gateway';
    /* True once the user has opened something themselves, so auto-focus stops second-guessing them. */
    userChoseSection = false;

    SECTION_ORDER = ['gateway', 'site', 'paymenttype', 'permissions', 'methods', 'component', 'portal'];


    /**
     * Builds one section header.
     *
     * The summary is the point of this layout: a folded section has to say what it decided, not
     * just that it is finished. "Done" tells an admin nothing they can act on; "Stripe, Sandbox,
     * connected" tells them whether it is the thing they meant.
     */
    section(id, done, summary) {
        const open = this.openSection === id;
        const number = String(this.SECTION_ORDER.indexOf(id) + 1).padStart(2, '0');

        const cls = open ? 'pf-sec pf-sec-open' : 'pf-sec';

        /*
         * The pill reports whether the section is finished, never that it is open. With one
         * section on the page "Open" would be describing the only thing the admin can see, and
         * it would cost them the one status the header is there to carry.
         */
        const pillCls = done ? 'pf-sec-pill pf-sec-pill-ok' : 'pf-sec-pill';
        const pillText = done ? 'Done' : 'To do';

        return {
            id,
            number,
            open,
            done,
            summary: summary || '',
            cls,
            pillCls,
            pillText,
            chevronCls: open ? 'pf-sec-chev pf-sec-chev-open' : 'pf-sec-chev'
        };
    }

    get gatewaySection() {
        /*
         * Describes the merchant's ACTIVE connection, not whatever the picker happens to be
         * showing. currentConnection follows the picker, which is undefined until somebody
         * chooses a gateway - so using it here said "No processor connected" next to a Done
         * pill every time the page loaded.
         */
        const live = (this.gateways || []).find((g) => g.isActive);
        if (!live) {
            return this.section('gateway', false, 'No processor connected');
        }
        const env = live.environment === 'Live' ? 'Live Mode' : 'Test Mode';
        const summary = `${live.gatewayName} · ${env} · ${live.connectionStatus || 'Draft'}`;
        return this.section('gateway', this.state?.gatewayConfigured === true, summary);
    }

    get siteSection() {
        const r = this.siteRecord;
        const summary = r
            ? [r.siteName, r.siteUrl].filter(Boolean).join(' · ')
            : 'No site configured';
        return this.section('site', this.state?.siteConfigured === true, summary);
    }

    /*
     * "Done" here is purely local (at least one type enabled) - there is no SetupState flag for
     * this section, since it does not exist in PayForceConfigController.getSetupState. Adding one
     * there would mean editing that method's existing computation; this stays self-contained
     * instead.
     */
    get paymentTypeSection() {
        const on = this.paymentTypes.filter((t) => t.isEnabled).map((t) => t.requestType);
        const summary = on.length ? on.join(', ') : 'Nothing enabled';
        return this.section('paymenttype', on.length > 0, summary);
    }

    get permissionsSection() {
        const done = this.state?.permissionsConfigured === true;
        /*
         * Counted across every set on the rail, not just the one on screen: the step asks whether
         * anybody has access at all, and reading only the selected set made the summary change as
         * the admin clicked around without anything having been granted or revoked. Read off the
         * same list the rail renders, so the total and the count of sets beside it always describe
         * the same sets.
         */
        const shown = this.permissionSets;
        const held = shown.reduce((n, p) => n + (p.assignmentCount || 0), 0);
        const summary = done
            ? `${held} ${held === 1 ? 'assignment' : 'assignments'} across ${shown.length} sets`
            : 'Nobody has access yet';
        return this.section('permissions', done, summary);
    }

    get methodsSection() {
        /* Two rows can carry the same type, and naming it twice reads as a bug, not as two methods. */
        const on = [...new Set(this.methods.filter((m) => m.isEnabled).map((m) => m.methodType))];
        const summary = on.length ? on.join(', ') : 'Nothing enabled';
        return this.section('methods', this.state?.methodsConfigured === true, summary);
    }

    get componentSection() {
        const live = this.allMappings.filter((m) => m.enabled);
        let summary = 'No object mapped';
        if (live.length) {
            const first = `${live[0].objectLabel} → ${live[0].amountField}`;
            summary = live.length > 1 ? `${first} +${live.length - 1} more` : first;
        }
        return this.section('component', live.length > 0, summary);
    }

    get portalSection() {
        const theme = this.design && this.design.theme;
        return this.section('portal', !!theme, theme ? `${theme} theme` : 'Default theme');
    }


    /*
     * The six sections as one strip. This is the only way to move between them now, so it also
     * carries the status the folded rows used to show: a tick for finished, the number otherwise,
     * and the full name plus summary in the tooltip that the short label had to drop.
     */
    STEP_LABELS = {
        gateway: 'Gateway',
        site: 'Site',
        paymenttype: 'Payment Type',
        permissions: 'Profiles',
        methods: 'Methods',
        component: 'Mapping',
        portal: 'Portal'
    };

    get stepperItems() {
        const sections = [
            this.gatewaySection,
            this.siteSection,
            this.paymentTypeSection,
            this.permissionsSection,
            this.methodsSection,
            this.componentSection,
            this.portalSection
        ];

        return sections.map((sec) => {
            let cls = 'pf-step';
            let dotCls = 'pf-step-dot';
            if (sec.open) {
                cls += ' pf-step-on';
                dotCls += ' pf-step-dot-on';
            } else if (sec.done) {
                cls += ' pf-step-done';
                dotCls += ' pf-step-dot-done';
            }
            return {
                id: sec.id,
                cls,
                dotCls,
                /* A finished step shows a tick; an unfinished one shows its number. */
                dotText: sec.done && !sec.open ? '\u2713' : String(Number(sec.number)),
                label: this.STEP_LABELS[sec.id],
                /* The tooltip carries the full name the segment had to shorten. */
                title: sec.summary ? `${this.STEP_LABELS[sec.id]} — ${sec.summary}` : this.STEP_LABELS[sec.id],
                current: sec.open ? 'step' : 'false'
            };
        });
    }

    /* A segment always opens its section. Toggling from up here would leave nothing open. */
    handleStepJump(event) {
        this.goToSection(event.currentTarget.dataset.id);
    }

    // ---------------------------------------------------------------- moving between sections

    get sectionIndex() {
        return this.SECTION_ORDER.indexOf(this.openSection);
    }

    /* Disabled rather than hidden at the two ends, so the footer does not reshuffle as you move. */
    get backDisabled() {
        return this.busy || this.sectionIndex <= 0;
    }

    get nextDisabled() {
        return this.busy || this.sectionIndex < 0 || this.sectionIndex >= this.SECTION_ORDER.length - 1;
    }

    /**
     * Opens a section and records it as where this admin was.
     *
     * keepNotice exists for the save-then-move path: the "Site configuration saved." message is
     * the confirmation that the save landed, and clearing it on the way out would move the admin
     * on with no evidence anything happened.
     */
    goToSection(id, keepNotice) {
        if (!id || this.SECTION_ORDER.indexOf(id) < 0) {
            return;
        }
        this.userChoseSection = true;
        this.openSection = id;
        remember(SECTION_KEY, id);
        this.error = undefined;
        if (!keepNotice) {
            this.notice = undefined;
        }
        /*
         * The new section renders where the old one was. Portal design runs several screens long,
         * so a Continue pressed at its foot would otherwise leave the admin scrolled well past the
         * top of whatever just replaced it.
         */
        requestAnimationFrame(() => {
            const strip = this.template.querySelector('.pf-steps-scroll');
            if (strip) {
                strip.scrollIntoView({ block: 'start' });
            }
        });
    }

    handleBack() {
        this.goToSection(this.SECTION_ORDER[this.sectionIndex - 1]);
    }

    handleNext() {
        this.goToSection(this.SECTION_ORDER[this.sectionIndex + 1]);
    }

    /**
     * Save what the open section holds, then move on - but only if the save actually landed.
     *
     * run() reports failure by setting this.error rather than throwing, so moving on regardless
     * would carry the admin to the next section while the message explaining what went wrong
     * scrolled away behind them, having apparently succeeded.
     */
    async handleSaveAndNext() {
        if (this.openSection === 'gateway') {
            await this.handleSaveGateway();
        } else if (this.openSection === 'site') {
            await this.handleSaveSite();
        }
        if (this.error) {
            return;
        }
        this.goToSection(this.SECTION_ORDER[this.sectionIndex + 1], true);
    }

    /* A connection needs a gateway picked and a name; Apex fills the rest in from those. */
    get cannotSaveGateway() {
        return this.busy || !this.selectedGateway || !this.gatewayNameValue || this.missingRequiredStripeCredentials;
    }

    /** Test connection needs a saved row to test and, for Stripe, both required keys on file. */
    get cannotTestConnection() {
        return this.busy || !this.currentConnection || this.missingRequiredStripeCredentials;
    }

    /**
     * True when Stripe is the gateway on screen and either the API Key or the Secret Key is
     * neither freshly typed nor already on file. Scoped to Stripe only - the other gateways were
     * not asked for this, and PayPal/Authorize.Net's own required fields differ enough (three
     * slots, not two) that the same rule would not fit them without guessing at intent.
     *
     * A connection whose own Connection_Status__c already reads Tested or Active is treated as
     * proof on its own, ahead of the vault's read-back flags: PayForceCredentialService's read
     * path (ConnectApi.getCredential) can come back empty for a principal that a real callout -
     * Test Connection's own probe included - authenticates against successfully just fine, since
     * the two are different platform capabilities. Gating on the read-back flags alone would then
     * lock a payer-facing, already-working connection out of being re-tested or re-saved over a
     * display quirk, which is a worse failure than the one this exists to prevent.
     */
    get missingRequiredStripeCredentials() {
        if (this.selectedGateway !== 'Stripe') {
            return false;
        }
        const c = this.currentConnection;
        const proven = !!(c && (c.isActive || c.connectionStatus === 'Tested' || c.connectionStatus === 'Active'));
        if (proven) {
            return false;
        }
        return !this.hasEffectiveSecret('apiKey') || !this.hasEffectiveSecret('secretKey');
    }

    /** Whether a vault slot has a value to send - typed this session, or already stored. */
    hasEffectiveSecret(key) {
        if ((this.secretForm[key] || '').trim().length > 0) {
            return true;
        }
        const status = this.credentialStatus;
        if (key === 'apiKey') {
            return !!(status && status.hasApiKey);
        }
        if (key === 'secretKey') {
            return !!(status && status.hasSecretKey);
        }
        return false;
    }

    /* Everything else on the form can be filled in later; these two records need names. */
    get cannotSaveSite() {
        return this.busy || !this.siteNameValue || !this.businessProfileValue;
    }

    get cannotSaveDesign() {
        return this.busy || !this.design;
    }

    // ---------------------------------------------------------------- page chrome

    get merchantName() {
        return this.state?.merchantName || 'GatewayForce';
    }

    /* Live or sandbox is the single most consequential fact on this page, so it is stated up top. */
    get isLiveEnvironment() {
        return this.state?.isLive === true;
    }
    get environmentLabel() {
        return this.isLiveEnvironment ? 'Live Mode' : 'Test Mode';
    }
    get environmentClass() {
        return this.isLiveEnvironment ? 'pf-hub-env pf-hub-env-live' : 'pf-hub-env';
    }

    get readinessLabel() {
        const s = this.state;
        if (!s) {
            return '';
        }
        const left = (s.totalSteps || 0) - (s.completedSteps || 0);
        if (left <= 0) {
            return 'Everything configured';
        }
        return `${left} still to do`;
    }

    get state() {
        return this._wiredState?.data;
    }

    isDone(index) {
        const step = STEPS[index];
        const s = this.state;
        return !!(step.flag && s && s[step.flag] === true);
    }

    get groupTabs() {
        return GROUPS.map((g) => {
            const done = g.steps.filter((i) => this.isDone(i)).length;
            const active = g.id === this.activeGroup;
            /*
             * The count only appears on the railed group. Everywhere else the other steps are not
             * reachable any more, so a tally of them was counting things the user cannot visit -
             * which reads as work outstanding rather than as work that no longer exists.
             */
            const counted = g.id === RAILED_GROUP;
            return {
                ...g,
                progress: counted ? `${done}/${g.steps.length}` : '',
                showProgress: counted,
                cls: active ? 'pf-wtab pf-wtab-active' : 'pf-wtab',
                iconCls: active ? 'pf-wtab-icon pf-wtab-icon-on' : 'pf-wtab-icon',
                nameCls: active ? 'pf-wtab-name pf-wtab-name-on' : 'pf-wtab-name',
                pillCls: active ? 'pf-wtab-pill pf-wtab-pill-on' : 'pf-wtab-pill'
            };
        });
    }

    /*
     * The rail belongs to Admin Gateway Settings only. Its four steps are the ones an admin
     * genuinely jumps between while wiring things up; the other groups are walk-throughs where
     * Back and Continue are the whole story, so a rail there was just a second column of chrome.
     */
    get showPath() {
        return this.activeGroup === RAILED_GROUP;
    }

    get shellClass() {
        return this.showPath ? 'pf-wshell pf-wshell-railed' : 'pf-wshell';
    }

    /** The rail shows only the active group's steps, numbered within that group. */
    get pathItems() {
        const group = GROUPS.find((g) => g.id === this.activeGroup) || GROUPS[0];
        return group.steps.map((i, posInGroup) => {
            const step = STEPS[i];
            const done = this.isDone(i);
            const current = i === this.stepIndex;
            let cls = 'pf-path-item';
            if (done) {
                cls += ' pf-done';
            }
            if (current) {
                cls += ' pf-current';
            }
            const status = done ? 'complete' : current ? 'in progress' : 'not started';
            return {
                key: step.id,
                index: i,
                number: posInGroup + 1,
                title: step.title,
                sub: step.sub,
                done,
                cls,
                label: `Step ${posInGroup + 1}, ${step.title}, ${status}`
            };
        });
    }

    get current() {
        return STEPS[this.stepIndex] || STEPS[0];
    }

    get currentGroup() {
        return GROUPS.find((g) => g.steps.indexOf(this.stepIndex) >= 0) || GROUPS[0];
    }

    /*
     * Only the railed group counts steps. Elsewhere the rail is gone and the group is walked with
     * Back and Continue, so a running tally was a number with nothing to point at.
     */
    get eyebrow() {
        const g = this.currentGroup;
        if (g.id !== RAILED_GROUP) {
            return g.label;
        }
        const pos = g.steps.indexOf(this.stepIndex) + 1;
        return `Step ${pos} of ${g.steps.length} · ${g.label}`;
    }

    get eyebrowIcon() {
        return EYEBROW_ICON;
    }

    // ------------------------------------------------------------------ panel content

    get panel() {
        return PANELS[this.current.id] || {};
    }

    get showGateway() {
        return this.current.id === 'gateway';
    }
    get showSite() {
        return this.current.id === 'site';
    }
    get showPermissions() {
        return this.current.id === 'permissions';
    }
    get showMethods() {
        return this.current.id === 'methods';
    }
    get showComponent() {
        return this.current.id === 'component';
    }

    /** The grey Salesforce breadcrumb chip. Only the component step defines one. */
    get sfContext() {
        return this.panel.sfContext;
    }

    /**
     * The prototype hardcodes "deployed". Here the banner reports what is actually enabled, so the
     * step cannot claim a component is live when no object can raise a payment link.
     */
    get mappingBanner() {
        const rows = this.mappings;
        if (!rows.length) {
            return null;
        }
        const names = rows.map((r) => r.objectApiName).join(', ');
        return {
            cls: 'pf-banner pf-banner-ok',
            text: `Component active — enabled on ${names}`
        };
    }
    get showPortal() {
        return this.current.id === 'portaldesign';
    }
    get showGoLive() {
        return this.current.id === 'golive';
    }
    /** Steps the platform can describe but not yet drive from here. */
    get showInfoOnly() {
        return ['checkout', 'testpayment', 'transaction', 'raiseissue', 'reports'].indexOf(this.current.id) >= 0;
    }

    get gateways() {
        return (this._wiredGateways?.data || []).map((g) => ({
            ...g,
            tone: g.isActive ? 'pf-badge pf-ok' : 'pf-badge',
            stateText: g.isActive ? 'Active' : g.connectionStatus,
            credentialText: g.namedCredential || 'Not set',
            canActivate: !g.isActive
        }));
    }

    get hasGateways() {
        return this.gateways.length > 0;
    }


    get sites() {
        return (this._wiredSites?.data || []).map((s) => ({
            id: s.id,
            name: s.name,
            siteName: s.siteName,
            siteUrl: s.siteUrl || '—',
            layout: s.checkoutLayout || '—',
            guest: s.guestAccessEnabled ? 'Yes' : 'No',
            tone: s.isActive ? 'pf-badge pf-ok' : 'pf-badge',
            stateText: s.isActive ? 'Active' : 'Inactive'
        }));
    }

    get hasSites() {
        return this.sites.length > 0;
    }

    get methods() {
        return (this._wiredMethods?.data || []).map((m) => ({
            ...m,
            key: m.methodType,
            toggleCls: m.isEnabled ? 'pf-toggle pf-toggle-on' : 'pf-toggle',
            toggleLabel: m.isEnabled ? `Turn ${m.methodType} off` : `Turn ${m.methodType} on`,
            nextState: m.isEnabled ? 'false' : 'true'
        }));
    }

    get hasMethods() {
        return this.methods.length > 0;
    }

    /**
     * Request types with no working path on a given gateway. Recurring Payment is Stripe-only at
     * the Apex layer - PayForceRecurringPaymentService.resolveStripeGateway refuses anything else
     * outright. EMI's own link generation is gateway-agnostic, but its instalments only auto-charge
     * through a saved Stripe card (see the Auto-Charge batch), so offering either on a merchant
     * whose active gateway is Authorize.Net would put a button on the Request a Payment card that
     * cannot actually be completed the way it promises.
     */
    UNSUPPORTED_PAYMENT_TYPES_BY_GATEWAY = {
        'Authorize.Net': new Set(['Recurring Payment', 'EMI']),
        // PayPal here takes one-time payments only - no subscription or instalment path is built for it.
        PayPal: new Set(['Recurring Payment', 'EMI']),
        // Braintree here is one-time card and ACH payments only - no subscription or instalment path is built.
        Braintree: new Set(['Recurring Payment', 'EMI']),
        // Razorpay here takes one-time payments only - Razorpay Subscriptions and EMI are not built for it.
        Razorpay: new Set(['Recurring Payment', 'EMI'])
    };

    get activeGatewayName() {
        const active = this.gateways.find((g) => g.isActive);
        return active ? active.gatewayName : null;
    }

    get paymentTypes() {
        const unsupported = this.UNSUPPORTED_PAYMENT_TYPES_BY_GATEWAY[this.activeGatewayName] || new Set();
        return (this._wiredPaymentTypes?.data || []).map((t) => {
            const isUnsupported = unsupported.has(t.requestType);
            return {
                ...t,
                key: t.requestType,
                toggleCls: t.isEnabled ? 'pf-toggle pf-toggle-on' : 'pf-toggle',
                toggleLabel: t.isEnabled ? `Turn ${t.requestType} off` : `Turn ${t.requestType} on`,
                nextState: t.isEnabled ? 'false' : 'true',
                isUnsupported,
                toggleDisabled: this.busy || isUnsupported,
                unsupportedMessage: isUnsupported
                    ? `This payment gateway does not support ${t.requestType}.`
                    : ''
            };
        });
    }

    get hasPaymentTypes() {
        return this.paymentTypes.length > 0;
    }

    get mappings() {
        return this._wiredMappings?.data || [];
    }

    get hasMappings() {
        return this.mappings.length > 0;
    }

    /**
     * Text colour for a given surface: near-black on a light one, near-white on a dark one.
     *
     * Ink used to be an alias for the page background, which only held together while the card
     * was dark - the two happened to contrast. Pick a light card and the text went white on
     * white, so the default palette could never be a white card with black text.
     */
    inkOn(hex) {
        const m = /^#?([0-9a-f]{6})$/i.exec(String(hex || '').trim());
        if (!m) {
            return '#16171A';
        }
        const n = parseInt(m[1], 16);
        const chan = (c) => {
            const v = c / 255;
            return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
        };
        /* Relative luminance, per WCAG. Above 0.45 the surface reads as light. */
        const L =
            0.2126 * chan((n >> 16) & 255) + 0.7152 * chan((n >> 8) & 255) + 0.0722 * chan(n & 255);
        return L > 0.45 ? '#16171A' : '#FFFFFF';
    }

    /**
     * Maps the picklist labels used by the Typography selects to real CSS font-weight numbers.
     *
     * The design record stores the label ("Semibold"), not a number, because that is what the
     * picklist and the saved record both use. The preview and the specimen box need an actual
     * font-weight value, so this is the one place that translation happens.
     */
    weightValue(name, fallback) {
        const map = { Regular: 400, Medium: 500, Semibold: 600, Bold: 700, Extrabold: 800 };
        return map[name] || fallback;
    }

    /**
     * The custom properties every part of the Live Preview paints from.
     *
     * --pv-bg-image, --pv-font-family, --pv-heading-weight and --pv-body-weight are set once
     * here, on the outer .pf-preview element, and cascade down into the header, card and footer
     * — so Background Image URL and Typography reach the whole preview without the header/card/
     * footer each needing their own inline style.
     */
    get previewStyle() {
        const d = this.design;
        if (!d) {
            return '';
        }
        const bgImage = d.backgroundImageUrl ? `url("${d.backgroundImageUrl}")` : 'none';
        return [
            `--pv-ground:${d.backgroundColor}`,
            `--pv-card:${d.primaryColor}`,
            `--pv-ink:${this.inkOn(d.primaryColor)}`,
            `--pv-page-ink:${this.inkOn(d.backgroundColor)}`,
            `--pv-accent:${d.accentColor}`,
            `--pv-muted:${d.mutedColor}`,
            `--pv-bg-image:${bgImage}`,
            `--pv-font-family:'${d.fontFamily || 'Salesforce Sans'}'`,
            `--pv-heading-weight:${this.weightValue(d.headingWeight, 800)}`,
            `--pv-body-weight:${this.weightValue(d.bodyWeight, 400)}`
        ].join(';');
    }

    /**
     * The design handed to c-payforce-checkout-surface, which IS the checkout page component.
     *
     * WHY THIS MAPPER EXISTS, AND WHAT IT IS NOT
     *   On a real checkout this shape is built server-side by PayForceCheckoutDesign from the saved
     *   Site_Configuration__c. Here it is built from the form as the merchant types, because the
     *   whole point of a live preview is to show work that has not been saved yet - a round trip to
     *   Apex on every keystroke would be neither live nor cheap.
     *
     *   So this is deliberately a MECHANICAL mirror of that builder: field to field, same names,
     *   same fallbacks, and no judgement of its own. Everything that could actually diverge - the
     *   markup, the ordering rule, the styling - lives in the shared component and is not duplicated
     *   here. Anything added to PayForceCheckoutDesign.Surface needs one line here and nowhere else.
     */
    get previewDesign() {
        const d = this.design || {};
        const ground = d.backgroundColor || '#F7F8F0';
        const card = d.primaryColor || '#355872';
        const accent = d.accentColor || '#9CD5FF';
        return {
            theme: {
                ground,
                card,
                /* Ink is read off the surface it sits on, exactly as the Apex builder does. */
                ink: this.inkOn(card),
                pageInk: this.inkOn(ground),
                muted: d.mutedColor || '#7AAACE',
                accent,
                btnInk: this.inkOn(accent),
                font: d.fontFamily || 'Salesforce Sans'
            },
            sectionOrder: this.previewSectionOrder,
            rowOrder: this.cardRowOrder,

            showHeader: d.showPortalBranding === true,
            headerText: d.headerText,
            headerBackgroundColor: this.headerBgValue,
            headerTextColor: this.headerTextValue,
            logoPlacement: d.logoPlacement || 'Center',
            logoUrl: d.logoUrl,

            showFooter: d.showFooter === true,
            showLogoInFooter: d.showLogoInFooter === true,
            footerText: d.footerText,
            footerBackgroundColor: this.footerBgValue,
            footerTextColor: this.footerTextValue,
            copyrightText: d.copyrightText,
            socialLinks: d.socialLinks,
            footerAlignment: d.footerAlignment || 'Center',

            backgroundImageUrl: d.backgroundImageUrl,
            fontSize: String(d.fontSize || '14px').replace(/[^0-9]/g, '') || '14',
            headingWeight: String(this.weightValue(d.headingWeight, 800)),
            bodyWeight: String(this.weightValue(d.bodyWeight, 400)),

            layout: d.checkoutLayout || 'Single Card'
        };
    }

    /** The enabled methods, as the checkout surface takes them: plain labels in configured order. */
    get previewMethodLabels() {
        return (this.methods || []).filter((m) => m.isEnabled).map((m) => m.methodType);
    }

    /**
     * A block or row was dragged in the preview.
     *
     * Held in component state AND written onto the design, so it travels with the next Save like
     * every other setting. Until this existed the drag worked visually and persisted nowhere: a
     * merchant rearranged the page, saved, reloaded, and found the shipped order back - and no
     * payer ever saw the arrangement at all.
     */
    handlePreviewOrder(event) {
        const detail = event.detail || {};
        if (detail.sectionOrder) {
            this.previewSectionOrder = detail.sectionOrder;
        }
        if (detail.rowOrder) {
            this.cardRowOrder = detail.rowOrder;
        }
        if (this.design) {
            this.design = {
                ...this.design,
                sectionOrder: this.previewSectionOrder.join(','),
                cardRowOrder: this.cardRowOrder.join(',')
            };
        }
    }

    /** A preset reads as selected when all four of its colours match what is in the form. */
    get presetButtons() {
        const d = this.design || {};
        return (this.presets || []).map((p) => {
            const on =
                p.ground === d.backgroundColor &&
                p.card === d.primaryColor &&
                p.accent === d.accentColor &&
                p.muted === d.mutedColor;
            return {
                ...p,
                cls: on ? 'pf-option-card pf-option-selected' : 'pf-option-card',
                dotStyle: `background:${p.card}`,
                dot2Style: `background:${p.accent}`
            };
        });
    }

    /** Every select on the form is the same shape, so one helper builds them all. */
    options(values, current) {
        return values.map((v) => ({ value: v, label: v, selected: v === current }));
    }

    get headingWeightOptions() {
        return this.options(['Regular', 'Medium', 'Semibold', 'Bold', 'Extrabold'], this.design && this.design.headingWeight);
    }
    get bodyWeightOptions() {
        return this.options(['Regular', 'Medium', 'Semibold'], this.design && this.design.bodyWeight);
    }
    get placementOptions() {
        return this.options(['Left', 'Center', 'Right'], this.design && this.design.logoPlacement);
    }
    get navOptions() {
        return this.options(['Minimal', 'Standard', 'Expanded'], this.design && this.design.navigationAppearance);
    }
    get alignmentOptions() {
        return this.options(['Left', 'Center', 'Right'], this.design && this.design.footerAlignment);
    }

    /* A native colour input rejects an empty value, so the optional header and footer colours fall
       back to a sensible visible default rather than rendering as black. */
    get headerBgValue() {
        return (this.design && this.design.headerBackgroundColor) || '#FFFFFF';
    }
    get headerTextValue() {
        return (this.design && this.design.headerTextColor) || (this.design && this.design.primaryColor) || '#032D60';
    }
    get footerBgValue() {
        return (this.design && this.design.footerBackgroundColor) || '#FFFFFF';
    }
    get footerTextValue() {
        return (this.design && this.design.footerTextColor) || '#706E6B';
    }

    get lightModeClass() {
        return this.design && this.design.themeMode === 'Dark' ? 'pf-seg-btn' : 'pf-seg-btn pf-seg-on';
    }
    get darkModeClass() {
        return this.design && this.design.themeMode === 'Dark' ? 'pf-seg-btn pf-seg-on' : 'pf-seg-btn';
    }
    toggleClass(on) {
        return on ? 'pf-toggle pf-toggle-on' : 'pf-toggle';
    }
    get brandingToggleClass() {
        return this.toggleClass(this.design && this.design.showPortalBranding);
    }
    get footerToggleClass() {
        return this.toggleClass(this.design && this.design.showFooter);
    }
    get footerLogoToggleClass() {
        return this.toggleClass(this.design && this.design.showLogoInFooter);
    }

    /** Custom lights up only when no preset matches what is in the form. */
    get customCardClass() {
        const anySelected = this.presetButtons.some((p) => p.cls.indexOf('pf-option-selected') >= 0);
        return anySelected ? 'pf-option-card pf-option-static' : 'pf-option-card pf-option-static pf-option-selected';
    }

    /**
     * Style for the Typography specimen box in the settings form.
     *
     * Carries the same font-family and font-size as the live preview, plus the heading/body
     * weight as CSS custom properties (--sp-heading-weight / --sp-body-weight) so the sample text
     * shown while editing matches what Live Preview is about to render.
     */
    get specimenStyle() {
        const d = this.design || {};
        const size = (d.fontSize || '14px').replace(/[^0-9]/g, '') || '14';
        const family = d.fontFamily || 'Salesforce Sans';
        return [
            `font-size:${size}px`,
            `color:${d.primaryColor || '#16171A'}`,
            `font-family:'${family}'`,
            `--sp-heading-weight:${this.weightValue(d.headingWeight, 800)}`,
            `--sp-body-weight:${this.weightValue(d.bodyWeight, 500)}`
        ].join(';');
    }

    get previewMerchantName() {
        const m = (this.merchants || []).find((x) => x.id === this.merchantId);
        return (this.design && this.design.siteName) || (m && m.name) || 'Your merchant';
    }

    get headerStyle() {
        const d = this.design || {};
        const align = (d.logoPlacement || 'Center').toLowerCase();
        const justify = align === 'left' ? 'flex-start' : align === 'right' ? 'flex-end' : 'center';
        return `background:${this.headerBgValue};color:${this.headerTextValue};align-items:${justify}`;
    }
    get footerStyle() {
        const align = ((this.design && this.design.footerAlignment) || 'Center').toLowerCase();
        const items = align === 'left' ? 'flex-start' : align === 'right' ? 'flex-end' : 'center';
        return `background:${this.footerBgValue};color:${this.footerTextValue};align-items:${items}`;
    }
    get cardStyle() {
        const d = this.design || {};
        const size = (d.fontSize || '14px').replace(/[^0-9]/g, '') || '14';
        return `font-size:${size}px`;
    }

    get fontOptions() {
        const current = this.design ? this.design.fontFamily : null;
        return ['Salesforce Sans', 'Inter', 'Roboto', 'Helvetica', 'Arial', 'Georgia'].map((v) => ({
            value: v,
            label: v,
            selected: v === current
        }));
    }

    get sizeOptions() {
        return this.options(['13px', '14px', '15px', '16px', '18px'], this.design && this.design.fontSize);
    }

    get layoutOptions() {
        const current = this.design ? this.design.checkoutLayout : null;
        return ['Single Card', 'Split', 'Brand Band', 'Wizard', 'Invoice First', 'Embedded'].map((v) => ({
            value: v,
            label: v,
            selected: v === current
        }));
    }

    get hasLogo() {
        return !!(this.design && this.design.logoUrl);
    }

    /* Full-screen preview modal - a native <dialog>, see payforceConfigHub.css on why. */
    showFullPreview = false;
    _bodyOverflow = null;

    /*
     * Order of the top-level blocks and the rows inside the payment card, both arrangeable by
     * dragging in the preview and both PERSISTED - see handlePreviewOrder.
     *
     * The row vocabulary is PayForceCheckoutDesign.ROW_IDS, and it must stay in step with it: the
     * surface drops an id it does not know and appends any known id this list forgot, so a stale
     * copy here does not break the preview - it just quietly moves the new rows to the bottom,
     * which is exactly what happened when the card became three fields instead of one.
     */
    previewSectionOrder = ['header', 'card', 'footer'];
    cardRowOrder = [
        'merchant', 'amount', 'meta', 'emi', 'customer', 'methods',
        'cardnumber', 'expiry', 'name', 'button', 'disclaimer'
    ];

    /**
     * Takes the saved order back out of a design and into the drag state.
     *
     * Blank means the merchant has never rearranged anything, so the shipped order stands. The
     * surface re-validates whatever arrives anyway - an unknown id is dropped and a missing known
     * one is appended - so a stale or hand-edited value cannot make a row vanish.
     */
    adoptSavedOrder(design) {
        const split = (value) =>
            String(value || '')
                .split(',')
                .map((part) => part.trim())
                .filter((part) => part.length > 0);
        const sections = split(design && design.sectionOrder);
        const rows = split(design && design.cardRowOrder);
        if (sections.length > 0) {
            this.previewSectionOrder = sections;
        }
        if (rows.length > 0) {
            this.cardRowOrder = rows;
        }
    }
    _draggedSectionId = null;
    _draggedRowId = null;
    dragOverSectionId = null;
    dragOverRowId = null;

    /**
     * Opens the popup by calling showModal() on the <dialog> itself - the browser call that
     * promotes it into the top layer, above everything in the document including whatever
     * Lightning Experience's own transformed container would otherwise trap it inside. The
     * dialog is always present in the template (see payforceConfigHub.html); .showModal() is
     * what actually makes it visible, not an if:true.
     */
    handleOpenFullPreview() {
        this.showFullPreview = true;
        /* Lock page scroll so the overlay reads as a true full-page layer, not just a viewport-sized box. */
        if (typeof document !== 'undefined' && document.body) {
            this._bodyOverflow = document.body.style.overflow;
            document.body.style.overflow = 'hidden';
        }
        const dialog = this.template.querySelector('.pf-preview-dialog');
        if (dialog && typeof dialog.showModal === 'function' && !dialog.open) {
            dialog.showModal();
        }
    }

    handleCloseFullPreview() {
        this.showFullPreview = false;
        this._draggedSectionId = null;
        this._draggedRowId = null;
        this.dragOverSectionId = null;
        this.dragOverRowId = null;
        if (typeof document !== 'undefined' && document.body) {
            document.body.style.overflow = this._bodyOverflow || '';
        }
        const dialog = this.template.querySelector('.pf-preview-dialog');
        if (dialog && dialog.open) {
            dialog.close();
        }
    }

    /**
     * The dialog's own native close event - fires for the x button (handleCloseFullPreview
     * calls dialog.close() directly, which raises this too) but also for the Escape key, which
     * the browser handles entirely on its own without ever calling handleCloseFullPreview. The
     * guard keeps the two paths from fighting: if state is already closed, there is nothing left
     * to reconcile.
     */
    handlePreviewDialogClosed = () => {
        if (this.showFullPreview) {
            this.handleCloseFullPreview();
        }
    };

    /** Moves draggedId to sit at targetId's position within order, returning a new array. */
    reorderIds(order, draggedId, targetId) {
        if (!draggedId || !targetId || draggedId === targetId) {
            return order;
        }
        const next = [...order];
        const from = next.indexOf(draggedId);
        const to = next.indexOf(targetId);
        if (from === -1 || to === -1) {
            return order;
        }
        next.splice(from, 1);
        next.splice(to, 0, draggedId);
        return next;
    }

    /* ----- drag-and-drop: top-level blocks (header / card / footer) ----- */
    handleSectionDragStart = (event) => {
        this._draggedSectionId = event.currentTarget.dataset.id;
        if (event.dataTransfer) {
            event.dataTransfer.effectAllowed = 'move';
            event.dataTransfer.setData('text/plain', this._draggedSectionId);
        }
    };
    handleSectionDragOver = (event) => {
        event.preventDefault();
        this.dragOverSectionId = event.currentTarget.dataset.id;
    };
    handleSectionDrop = (event) => {
        event.preventDefault();
        const targetId = event.currentTarget.dataset.id;
        this.previewSectionOrder = this.reorderIds(this.previewSectionOrder, this._draggedSectionId, targetId);
        this._draggedSectionId = null;
        this.dragOverSectionId = null;
    };
    handleSectionDragEnd = () => {
        this._draggedSectionId = null;
        this.dragOverSectionId = null;
    };

    /* ----- drag-and-drop: rows inside the payment card ----- */
    handleRowDragStart = (event) => {
        event.stopPropagation();
        this._draggedRowId = event.currentTarget.dataset.id;
        if (event.dataTransfer) {
            event.dataTransfer.effectAllowed = 'move';
            event.dataTransfer.setData('text/plain', this._draggedRowId);
        }
    };
    handleRowDragOver = (event) => {
        event.preventDefault();
        event.stopPropagation();
        this.dragOverRowId = event.currentTarget.dataset.id;
    };
    handleRowDrop = (event) => {
        event.preventDefault();
        event.stopPropagation();
        const targetId = event.currentTarget.dataset.id;
        this.cardRowOrder = this.reorderIds(this.cardRowOrder, this._draggedRowId, targetId);
        this._draggedRowId = null;
        this.dragOverRowId = null;
    };
    handleRowDragEnd = (event) => {
        event.stopPropagation();
        this._draggedRowId = null;
        this.dragOverRowId = null;
    };

    /** Ordered, drag-ready descriptors for the header / card / footer blocks. */
    get previewSections() {
        const flags = {
            header: { isHeader: true },
            card: { isCard: true },
            footer: { isFooter: true }
        };
        return this.previewSectionOrder.map((id) => {
            const cls = ['pf-pv-section'];
            if (this.showFullPreview) {
                cls.push('pf-pv-draggable');
            }
            if (this._draggedSectionId === id) {
                cls.push('pf-pv-dragging');
            }
            if (this.dragOverSectionId === id && this.dragOverSectionId !== this._draggedSectionId) {
                cls.push('pf-pv-drag-over');
            }
            return { id, key: id, wrapCls: cls.join(' '), ...flags[id] };
        });
    }

    /** Ordered, drag-ready descriptors for each row inside the payment card. */
    get cardRows() {
        const flagKey = {
            merchant: 'isMerchant',
            amount: 'isAmount',
            customer: 'isCustomer',
            methods: 'isMethods',
            cardnumber: 'isCardNumber',
            expiry: 'isExpiry',
            name: 'isName',
            button: 'isButton',
            disclaimer: 'isDisclaimer'
        };
        return this.cardRowOrder.map((id) => {
            const cls = ['pf-pv-row'];
            if (this.showFullPreview) {
                cls.push('pf-pv-draggable');
            }
            if (this._draggedRowId === id) {
                cls.push('pf-pv-dragging');
            }
            if (this.dragOverRowId === id && this.dragOverRowId !== this._draggedRowId) {
                cls.push('pf-pv-drag-over');
            }
            const row = { id, key: id, wrapCls: cls.join(' ') };
            row[flagKey[id]] = true;
            return row;
        });
    }

    get hasHeader() {
        return !!(this.design && this.design.headerContent);
    }

    get hasFooter() {
        return !!(this.design && this.design.footerContent);
    }

    // ================================================================ admin gateway settings

    /* Step 1 state. selectedGateway null means the picker is showing. */
    selectedGateway;
    gatewayEnv = 'Sandbox';
    gatewayForm = {};

    /* Step 2 state. */
    siteForm = {};

    /* Step 3 state. */

    /* Step 4 modal state. */

    // ---------------------------------------------------------------- step 1: gateway

    /*
     * Every entry here is a Gateway_Name__c picklist value with a deployed Named Credential
     * behind it. Offering anything else would let the admin build a connection the record
     * cannot store and the vault cannot hold a key for.
     */
    get gatewayChoices() {
        const base = [
            { key: 'Stripe', name: 'Stripe', icon: 'wallet', logo: STRIPE_LOGO },
            { key: 'Authorize.Net', name: 'Authorize.net', icon: 'shield', logo: AUTHORIZE_LOGO },
            { key: 'PayPal', name: 'PayPal', icon: 'wallet', logo: PAYPAL_LOGO },
            { key: 'Braintree', name: 'Braintree', icon: 'bank' },
            { key: 'Adyen', name: 'Adyen', icon: 'plug', logo: ADYEN_LOGO },
            { key: 'Square', name: 'Square', icon: 'receipt', logo: SQUARE_LOGO },
            { key: 'Razorpay', name: 'Razorpay', icon: 'bank', logo: RAZORPAY_LOGO }
        ];
        return base.map((g) => ({
            ...g,
            showLogo: !!g.logo && !this.failedLogos.has(g.key)
        }));
    }

    /* Static resources with no real image (e.g. a 0-byte placeholder) fail to load; this tracks
       which gateway keys have failed so the tile falls back to the icon instead of a broken image. */
    failedLogos = new Set();

    handleLogoError(event) {
        const key = event.currentTarget.dataset.key;
        this.failedLogos = new Set(this.failedLogos).add(key);
    }

    get showGatewayPicker() {
        return !this.selectedGateway;
    }

    /*
     * A connection that already exists is shown, not offered for editing.
     *
     * These details are set once and read often, and every one of them is a way to point live
     * payments at the wrong account. Reading them should not mean sitting one stray keystroke
     * away from changing them.
     */
    editingGateway = false;

    get gatewayViewMode() {
        return !this.showGatewayPicker && !this.editingGateway && !!this.currentConnection;
    }

    get gatewayFormMode() {
        return !this.showGatewayPicker && !this.gatewayViewMode;
    }

    handleEditGateway() {
        this.editingGateway = true;
        this.vaultOpen = true;
        this.notice = undefined;
        this.error = undefined;
    }

    handleCancelGatewayEdit() {
        this.editingGateway = false;
        this.gatewayForm = {};
        this.notice = undefined;
        this.error = undefined;
    }

    /* Back to the chooser. The saved connection is untouched; this only stops showing it. */
    handlePickAnotherGateway() {
        this.selectedGateway = undefined;
        this.editingGateway = false;
        this.gatewayForm = {};
        this.resetSecretEntry();
        this.notice = undefined;
        this.error = undefined;
    }

    /* Rows for the read-only view, so the template need not repeat the same markup six times. */
    get gatewayViewRows() {
        const c = this.currentConnection;
        return [
            { key: 'gateway', label: 'Gateway', value: this.selectedGateway || '—' },
            { key: 'env', label: 'Environment', value: this.isSandbox ? 'Test Mode' : 'Live Mode' },
            { key: 'name', label: 'Connection name', value: this.gatewayNameValue || '—' },
            { key: 'acct', label: 'Merchant account ID', value: this.merchantAccountValue || '—' },
            /*
             * On the summary because its absence is invisible otherwise, and it is the single most
             * likely reason a finished-looking checkout cannot take a card. "Not set" is a warning
             * an admin can act on; the key itself is public, so showing it costs nothing.
             */
            { key: 'pk', label: 'Publishable key', value: this.publishableKeyValue || 'Not set' },
            { key: 'cred', label: 'Named credential', value: this.namedCredentialValue || '—' },
            {
                key: 'state',
                label: 'Status',
                value: c && c.isActive ? 'Active' : c ? c.connectionStatus || 'Saved' : 'Not saved'
            }
        ];
    }

    get gatewayFormTitle() {
        const c = this.gatewayChoices.find((g) => g.key === this.selectedGateway);
        return `Connect ${c ? c.name : this.selectedGateway}`;
    }

    get isSandbox() {
        return this.gatewayEnv !== 'Live';
    }
    get sandboxTabClass() {
        return this.isSandbox ? 'pf-env-btn pf-env-sandbox pf-env-on' : 'pf-env-btn pf-env-sandbox';
    }
    get productionTabClass() {
        return this.isSandbox ? 'pf-env-btn pf-env-prod' : 'pf-env-btn pf-env-prod pf-env-on';
    }
    get credentialsLabel() {
        return this.isSandbox ? 'Test Mode credentials' : 'Live Mode credentials';
    }

    /** The connection for the chosen gateway in the environment currently on screen. */
    get currentConnection() {
        return this.gateways.find(
            (g) => g.gatewayName === this.selectedGateway && g.environment === this.gatewayEnv
        );
    }

    get connectionBadge() {
        const c = this.currentConnection;
        if (c && c.isActive) {
            return { cls: 'pf-badge pf-ok', text: 'Connected' };
        }
        if (c && (c.connectionStatus === 'Tested' || c.connectionStatus === 'Active')) {
            return { cls: 'pf-badge pf-info', text: 'Tested' };
        }
        return { cls: 'pf-badge', text: 'Not connected' };
    }

    connectionStateFor(env) {
        const c = this.gateways.find((g) => g.gatewayName === this.selectedGateway && g.environment === env);
        if (!c) {
            return 'Not configured';
        }
        return c.isActive ? 'Connected' : c.connectionStatus;
    }
    get sandboxState() {
        return this.connectionStateFor('Sandbox');
    }
    get productionState() {
        return this.connectionStateFor('Live');
    }

    get gatewayNameValue() {
        if (this.gatewayForm.name !== undefined) {
            return this.gatewayForm.name;
        }
        const c = this.currentConnection;
        return (c && c.name) || `${this.selectedGateway} ${this.gatewayEnv}`;
    }
    get merchantAccountValue() {
        if (this.gatewayForm.merchantAccountId !== undefined) {
            return this.gatewayForm.merchantAccountId;
        }
        const c = this.currentConnection;
        return (c && c.merchantAccountId) || '';
    }

    /**
     * The gateway's PUBLIC key, which the checkout hands to Stripe.js so it can mount the card
     * fields in our own page. Not a secret and deliberately not in the vault below - see the form.
     */
    get publishableKeyValue() {
        if (this.gatewayForm.publishableKey !== undefined) {
            return this.gatewayForm.publishableKey;
        }
        const c = this.currentConnection;
        return (c && c.publishableKey) || '';
    }

    /*
     * Braintree's Public Key is this same box: one public value, kept with the connection rather than in
     * the vault. Only the wording changes, so the admin is not told to paste a "pk_test_" Stripe key.
     */
    get isBraintreeSelected() {
        return this.selectedGateway === 'Braintree';
    }

    /*
     * Razorpay's Key ID is this same box too - the one public value of its pair, kept with the connection
     * rather than in the vault. The Key Secret goes in Keys & Secrets below.
     */
    get isRazorpaySelected() {
        return this.selectedGateway === 'Razorpay';
    }

    get publishableKeyLabel() {
        if (this.isRazorpaySelected) {
            return 'Key ID';
        }
        return this.isBraintreeSelected ? 'Public Key' : 'Publishable Key';
    }

    get publishableKeyPlaceholder() {
        if (this.isRazorpaySelected) {
            return 'rzp_test_...';
        }
        return this.isBraintreeSelected ? 'Braintree Public Key' : 'pk_test_...';
    }

    get publishableKeyTitle() {
        if (this.isRazorpaySelected) {
            return 'Razorpay Dashboard, Account & Settings, API Keys: the Key ID (starts rzp_test_ or rzp_live_). Never the Key Secret.';
        }
        return this.isBraintreeSelected
            ? 'Braintree Control Panel, Settings, API, your API key: the Public Key. Never the Private Key.'
            : 'Stripe Dashboard, Developers, API keys: the Publishable key. Public by design - never the secret key.';
    }

    get publishableKeyHelp() {
        if (this.isRazorpaySelected) {
            return 'The Key ID only. The Key Secret goes in Keys & Secrets below.';
        }
        return this.isBraintreeSelected
            ? 'The Public Key only. The Private Key and Merchant ID go in Keys & Secrets below.'
            : 'Public by design. The card fields on the checkout cannot appear without it.';
    }
    /*
     * The credential pair for each gateway and environment ships with the app, so the admin no
     * longer types this. Fall back to whatever the record already holds until the status wire
     * answers, so the box is never briefly blank on an existing connection.
     */
    get namedCredentialValue() {
        const s = this.credentialStatus;
        if (s && s.namedCredential) {
            return s.namedCredential;
        }
        const c = this.currentConnection;
        return (c && c.namedCredential) || '';
    }
    get showGatewayForm() {
        return this.showGateway && !!this.selectedGateway;
    }

    /** The bar exists for actions. A step with none does not get one. */
    get showFooter() {
        return this.showGatewayForm || this.showSite || this.showPortal;
    }

    /*
     * A key just typed into the vault has to reach the credential store before a test against it
     * means anything - otherwise this checks whatever key was already stored, silently ignoring
     * whatever the admin just pasted in.
     */
    async handleTestCurrent() {
        const c = this.currentConnection;
        if (!c) {
            this.error = 'Save the connection before testing it.';
            return;
        }
        if (this.missingRequiredStripeCredentials) {
            this.error = 'Enter both the API Key and the Secret Key before testing this connection.';
            return;
        }
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            /*
             * The same goes for the connection fields. The test reads the SAVED record, so a Public
             * Key typed into the box and never saved was tested as blank - "no Public Key saved" -
             * even though it was sitting right there on screen.
             */
            if (Object.keys(this.gatewayForm).length > 0) {
                await saveGatewayConnection({
                    recordId: c.id,
                    merchantId: this.merchantId,
                    name: this.gatewayNameValue,
                    gatewayName: this.selectedGateway,
                    environment: this.gatewayEnv,
                    merchantAccountId: this.merchantAccountValue,
                    publishableKey: this.publishableKeyValue,
                    namedCredential: this.namedCredentialValue
                });
                await refreshApex(this._wiredGateways);
            }
            if (this.typedSecretCount > 0) {
                await this.saveSecretsCall();
                this.secretForm = {};
                this.secretsVisible = false;
                await refreshApex(this._wiredCredStatus);
            }
            const result = await testConnection({ gatewayConnectionId: c.id });
            if (result.success) {
                this.notice = result.message;
            } else {
                this.error = result.message;
            }
            await refreshApex(this._wiredGateways);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    handleSelectGateway(event) {
        this.selectedGateway = event.currentTarget.dataset.key;
        /* Nothing is connected for this choice yet, so there is nothing to view - go to the form. */
        this.editingGateway = true;
        this.gatewayForm = {};
        this.resetSecretEntry();
        this.vaultOpen = true;
        this.notice = undefined;
        this.error = undefined;
    }

    handleChangeGateway() {
        this.selectedGateway = undefined;
        this.gatewayForm = {};
        this.resetSecretEntry();
    }

    handleGatewayEnv(event) {
        this.gatewayEnv = event.currentTarget.dataset.value;
        this.gatewayForm = {};
        this.resetSecretEntry();
        this.vaultOpen = true;
    }

    /*
     * A key typed for one gateway must never carry over to the next - and neither must its webhook
     * URL. getWebhookUrl's wire does not resolve the instant selectedGateway changes, so without
     * this the box (and the Copy button) kept showing the PREVIOUS gateway's URL until the new one
     * arrived: switch to PayPal and copy quickly enough, and what actually landed on the clipboard
     * was still Authorize.Net's. Clearing it here, in the one place every switch already runs
     * through, means the box is blank/disabled for that brief moment instead of wrong.
     */
    resetSecretEntry() {
        this.secretForm = {};
        this.secretsVisible = false;
        this.revealedSecrets = {};
        this.credentialStatus = undefined;
        this.webhookUrl = undefined;
        this.webhookCopied = false;
    }

    handleGatewayField(event) {
        this.gatewayForm = { ...this.gatewayForm, [event.target.dataset.field]: event.target.value };
    }

    /*
     * Save now covers the vault too - there is no separate button down in Keys & secrets any
     * more, so whatever is typed there has to go out in the same request as the connection
     * fields, or a key typed here and "Save" clicked would silently vanish with nothing stored.
     */
    /**
     * Saving a gateway connection and making it the merchant's live one used to be two separate
     * clicks - Save, then a since-removed Activate button. Nobody used the second click for
     * anything other than immediately following the first, so this now attempts it automatically:
     * one Save (or Save & Continue) is the whole flow.
     *
     * Automatic does not mean unconditional. GatewayConnectionTriggerHandler still owns the one
     * real rule (a connection may only go active from Connection_Status__c Tested or Active) and
     * still enforces it at the data layer - this only decides how the ordinary, expected case of
     * "not tested yet" reads to the admin: a plain notice telling them what is still needed, not
     * an error, because nothing went wrong. ERROR_STATUS_NOT_READY's wording is contract text
     * (GatewayConnectionTriggerHandlerTest asserts on it) - matched here, not duplicated by intent.
     */
    async handleSaveGateway() {
        if (this.missingRequiredStripeCredentials) {
            this.error = 'Enter both the API Key and the Secret Key before saving this connection.';
            return;
        }
        const c = this.currentConnection;
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const savedId = await saveGatewayConnection({
                recordId: c ? c.id : null,
                merchantId: this.merchantId,
                name: this.gatewayNameValue,
                gatewayName: this.selectedGateway,
                environment: this.gatewayEnv,
                merchantAccountId: this.merchantAccountValue,
                publishableKey: this.publishableKeyValue,
                namedCredential: this.namedCredentialValue
            });
            const savingSecrets = this.typedSecretCount > 0;
            if (savingSecrets) {
                await this.saveSecretsCall();
                this.secretForm = {};
                this.secretsVisible = false;
            }

            const savedText = savingSecrets ? 'Gateway connection and keys saved.' : 'Gateway connection saved.';
            const connectionId = c ? c.id : savedId;
            if (c && c.isActive) {
                // Already the live connection - nothing to activate, and re-asking would only cost
                // a round trip for no reason.
                this.notice = savedText;
            } else {
                try {
                    await activateGateway({ gatewayConnectionId: connectionId });
                    this.notice = `${savedText} This is now the merchant's active gateway.`;
                } catch (activationError) {
                    const activationMessage = this.readError(activationError);
                    this.notice = activationMessage.includes(NOT_TESTED_MESSAGE)
                        ? `${savedText} Test the connection, then save again to make it active.`
                        : `${savedText} It could not be made active: ${activationMessage}`;
                }
            }

            await Promise.all(
                [this._wiredGateways, this._wiredState, savingSecrets ? this._wiredCredStatus : null]
                    .filter(Boolean)
                    .map((w) => refreshApex(w))
            );
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
        this.gatewayForm = {};
        if (!this.error) {
            this.editingGateway = false;
        }
    }

    // ---------------------------------------------------------------- step 1b: credential vault

    /*
     * Four keys the admin can type. Which ones a gateway actually wants differs - see
     * credentialSlots, which renders only the subset PayForceCredentialService.visibleFields
     * names for the selected gateway, so the hint here can just name the real thing rather than
     * pretending all four are interchangeable everywhere.
     */
    SECRET_SLOTS = [
        {
            key: 'apiKey',
            inputId: 'g-api',
            label: 'API Key',
            hint: 'Publishable or client identifier the gateway issued you.',
            flag: 'hasApiKey'
        },
        {
            key: 'secretKey',
            inputId: 'g-secret',
            label: 'Secret Key',
            hint: 'Starts sk_. This is the only key GatewayForce sends to the gateway.',
            flag: 'hasSecretKey'
        },
        {
            key: 'webhookSecret',
            inputId: 'g-webhook',
            label: 'Webhook Secret',
            hint: 'Signs inbound webhooks so forged callbacks are rejected.',
            flag: 'hasWebhookSecret'
        },
        {
            key: 'signatureKey',
            inputId: 'g-signature',
            label: 'Signature Key',
            hint: 'Signs inbound webhooks with HMAC-SHA512 so forged callbacks are rejected.',
            flag: 'hasSignatureKey'
        }
    ];

    /*
     * A gateway's own name for one of the four generic slots above, where the generic one reads as
     * plain wrong rather than merely vague. PayPal is the case this exists for: its two credentials
     * are a Client ID and a Secret, not an "API Key", and its third box holds an identifier PayPal
     * itself calls a Webhook ID, not a signing secret the way Stripe's Webhook Secret is. Anything
     * not named here keeps SECRET_SLOTS' own label and hint - most gateways' generic wording is
     * already accurate for them.
     */
    GATEWAY_SECRET_LABELS = {
        PayPal: {
            apiKey: {
                label: 'Client ID',
                hint: 'PayPal Developer Dashboard: Apps & Credentials, your app, Client ID.'
            },
            secretKey: {
                label: 'Secret Key',
                hint: 'PayPal Developer Dashboard: Apps & Credentials, your app, Secret (click Show).'
            },
            webhookSecret: {
                label: 'Webhook ID',
                hint: 'Not a secret to type up front: paste the Webhook URL below into this app’s Webhooks ' +
                    'page in the PayPal Developer Dashboard first, then paste the Webhook ID PayPal shows back ' +
                    'here. Only needed so GatewayForce can apply a payment, refund or dispute PayPal reports on ' +
                    'its own - taking a payment works without it.'
            }
        },
        /*
         * Braintree asks for a Merchant ID, a Public Key and a Private Key. The Public Key is typed into
         * the Publishable Key box on the connection form (relabelled Public Key below), so only two
         * vault slots are offered (see PayForceCredentialService.GATEWAY_SECRET_FIELDS): secretKey is
         * the Private Key and webhookSecret the Merchant ID.
         */
        Braintree: {
            secretKey: {
                label: 'Private Key',
                hint: 'Braintree Control Panel: Settings, API, your API key, Private Key (click View). ' +
                    'It also verifies inbound webhooks, so no separate signing key is needed.'
            },
            webhookSecret: {
                label: 'Merchant ID',
                hint: 'Braintree Control Panel: Settings, API, Merchant ID. Not a secret, but kept with the keys.'
            }
        },
        /*
         * Razorpay asks for a Key ID, a Key Secret and a webhook secret of the admin's own choosing. The Key ID
         * is typed into the Key ID box on the connection form above, so two vault slots are offered
         * (see PayForceCredentialService.GATEWAY_SECRET_FIELDS).
         */
        Razorpay: {
            secretKey: {
                label: 'Key Secret',
                hint: 'Razorpay Dashboard: Account & Settings, API Keys. The secret is shown once when the key is generated. ' +
                    'It also checks the signature on every payment.'
            },
            webhookSecret: {
                label: 'Webhook Secret',
                hint: 'You choose this one: paste the Webhook URL below into Razorpay Dashboard, Account & Settings, ' +
                    'Webhooks, tick the payment events (payment.authorized, payment.captured, payment.failed), enter a secret ' +
                    'there, and type the same secret here. It lets GatewayForce record a payment whose payer closed the page ' +
                    'before it was confirmed.'
            }
        }
    };

    _wiredCredStatus;
    credentialStatus;
    secretForm = {};
    secretsVisible = false;
    /** Stored values fetched while the eye is open; see handleToggleSecretVisibility. */
    revealedSecrets = {};
    /* Set true wherever the gateway form is entered or the env tab is switched, so Keys & Secrets
       is expanded from the first render rather than waiting on a click nothing here asks for. */
    vaultOpen = false;

    @wire(getCredentialStatus, { gatewayName: '$selectedGateway', environment: '$gatewayEnv' })
    wiredCredentialStatus(result) {
        this._wiredCredStatus = result;
        if (result.data) {
            this.credentialStatus = result.data;
        }
    }

    get hasStoredSecrets() {
        const s = this.credentialStatus;
        return !!(s && (s.hasApiKey || s.hasSecretKey || s.hasWebhookSecret || s.hasSignatureKey));
    }

    get secretsBadge() {
        const s = this.credentialStatus;
        if (s && !s.managed) {
            return { cls: 'pf-badge', text: 'Unmanaged' };
        }
        if (!this.hasStoredSecrets) {
            return { cls: 'pf-badge', text: 'No keys stored' };
        }
        const n = this.credentialSlots.filter((slot) => slot.stored).length;
        return { cls: 'pf-badge pf-ok', text: `${n} stored` };
    }

    /**
     * Slots a gateway declares (PayForceCredentialService.GATEWAY_SECRET_FIELDS) but whose input box this page
     * does not draw. credentialSlots below still lists them, so the Webhook URL box that follows the webhook
     * slot keeps showing - only the input is left off the screen.
     */
    HIDDEN_SECRET_SLOTS_BY_GATEWAY = {};

    /** What the Keys & Secrets grid actually draws: credentialSlots without the hidden ones. */
    get visibleCredentialSlots() {
        const hidden = this.HIDDEN_SECRET_SLOTS_BY_GATEWAY[this.selectedGateway];
        return hidden ? this.credentialSlots.filter((slot) => !hidden.has(slot.key)) : this.credentialSlots;
    }

    /*
     * Which boxes are offered at all is PayForceCredentialService.visibleFields, not a decision
     * made here - this component has no `if (selectedGateway === 'Stripe')` of its own, on
     * purpose, so a gateway added to that Apex map shows up here with no LWC change. Among the
     * boxes it does offer, a Basic gateway like Stripe still only ever reads the secret key, so
     * the hint says so on the others rather than letting a typed value vanish with no explanation.
     */
    get credentialSlots() {
        const status = this.credentialStatus || {};
        const basic = status.credentialStyle === 'Basic';
        const visible = new Set(
            status.visibleFields && status.visibleFields.length
                ? status.visibleFields
                : this.SECRET_SLOTS.map((slot) => slot.key)
        );
        const overrides = this.GATEWAY_SECRET_LABELS[this.selectedGateway] || {};
        return this.SECRET_SLOTS.filter((slot) => visible.has(slot.key)).map((slot) => {
            const stored = status[slot.flag] === true;
            const unused = basic && slot.key !== 'secretKey';
            const named = overrides[slot.key] || slot;
            return {
                key: slot.key,
                inputId: slot.inputId,
                label: named.label,
                hint: unused ? `${named.hint} Not used by this gateway.` : named.hint,
                hintLabel: `About ${named.label}`,
                /*
                 * A stored key is never sent back to the browser - the vault cannot return it, and
                 * a secret in the page would defeat the point of storing it there. So a stored slot
                 * shows a fixed mask instead of an empty box: it reads as "there is a value here"
                 * without being one. Typing replaces it; an untouched mask is never submitted.
                 */
                value: Object.prototype.hasOwnProperty.call(this.secretForm, slot.key)
                    ? this.secretForm[slot.key]
                    : this.secretsVisible && this.revealedSecrets[slot.key]
                      ? this.revealedSecrets[slot.key]
                      : stored ? SECRET_MASK : '',
                stored,
                stateCls: stored ? 'pf-secret-state pf-secret-set' : 'pf-secret-state',
                stateText: stored ? 'Stored' : 'Not set',
                placeholder: stored ? 'Stored — retype to keep it' : 'Paste the value from your gateway',
                /*
                 * Whichever of the two lands in this gateway's visibleFields is the one that
                 * verifies an inbound webhook - Webhook Secret for a gateway that ships one,
                 * Signature Key for a gateway (Authorize.Net) that proves the same thing with an
                 * HMAC signature instead. That row, and only that row, carries the Webhook URL
                 * box below: both need the URL, and a gateway only ever shows one of the two.
                 */
                isWebhookSlot: slot.key === 'webhookSecret' || slot.key === 'signatureKey'
            };
        });
    }

    // ---------------------------------------------------------------- webhook URL

    /*
     * The URL that goes in the gateway's OWN webhook settings, not something typed here - it is
     * read-only and lives right under Webhook Secret because the two are configured together: the
     * URL tells the gateway where to send events, the secret is what proves an inbound one is
     * genuine. Built from the Site URL saved on the Site Setup step above, so it only appears once
     * that exists - see PayForceConfigController.getWebhookUrl for why.
     */
    _wiredWebhookUrl;
    webhookUrl;
    webhookCopied = false;

    /*
     * Keyed on the gateway being looked at, not only the merchant: each gateway's events arrive at a
     * different endpoint, so the URL beside Authorize.Net's keys must not be the one for Stripe. It
     * follows selectedGateway, which starts as the active gateway and changes as the admin moves
     * between them. Assigned unconditionally, so switching gateway never leaves the previous one's
     * URL on screen while the next arrives.
     */
    @wire(getWebhookUrl, { merchantId: '$merchantId', gatewayName: '$selectedGateway' })
    wiredWebhookUrl(result) {
        this._wiredWebhookUrl = result;
        this.webhookUrl = result.data;
    }

    get hasWebhookUrl() {
        return !!this.webhookUrl;
    }

    /*
     * One line, no jargon, used next to the Webhook URL label both on the read-only summary and
     * in the Keys & Secrets editor - the same wording in both places so an admin reads it once and
     * recognises it the second time, rather than two descriptions that might drift apart.
     */
    get webhookUrlHint() {
        const gateway = this.selectedGateway || 'the gateway';
        return `Paste this link into ${gateway}'s webhook settings so ${gateway} can tell Salesforce when a payment or subscription succeeds or fails.`;
    }

    get webhookCopyLabel() {
        return this.webhookCopied ? 'Copied' : 'Copy';
    }

    get webhookCopyIcon() {
        return this.webhookCopied ? 'check' : 'fileExport';
    }

    async handleCopyWebhookUrl() {
        if (!this.webhookUrl) {
            return;
        }
        const copied = await this.copyText(this.webhookUrl);
        if (!copied) {
            return;
        }
        this.webhookCopied = true;
        window.setTimeout(() => {
            this.webhookCopied = false;
        }, 2000);
    }

    /**
     * The Clipboard API needs a secure context and, in some embeddings, a permission this page
     * cannot always assume it has - a hidden textarea plus execCommand is the fallback every
     * browser still honours, so the button works the same whichever path succeeds.
     */
    async copyText(text) {
        try {
            await navigator.clipboard.writeText(text);
            return true;
        } catch (e) {
            try {
                const holder = document.createElement('textarea');
                holder.value = text;
                holder.style.position = 'fixed';
                holder.style.opacity = '0';
                this.template.querySelector('.pf-hub').appendChild(holder);
                holder.focus();
                holder.select();
                document.execCommand('copy');
                holder.remove();
                return true;
            } catch (fallbackError) {
                return false;
            }
        }
    }

    /* The Webhook URL box goes with whichever gateway has a webhook slot (see isWebhookSlot above). */
    get showWebhookUrl() {
        return this.credentialSlots.some((slot) => slot.isWebhookSlot);
    }

    get secretInputType() {
        return this.secretsVisible ? 'text' : 'password';
    }
    get secretToggleIcon() {
        return this.secretsVisible ? 'eyeOff' : 'eye';
    }
    get secretToggleLabel() {
        return this.secretsVisible ? 'Hide' : 'Show';
    }

    get credentialEndpoint() {
        const s = this.credentialStatus;
        return s && s.endpoint ? s.endpoint : 'the gateway endpoint';
    }

    get typedSecretCount() {
        return this.SECRET_SLOTS.filter((slot) => (this.secretForm[slot.key] || '').trim().length > 0).length;
    }

    handleSecretField(event) {
        // Whatever is typed over the mask replaces it; any leftover mask characters are not part of the key.
        const typed = event.target.value.split(SECRET_MASK_CHAR).join('');
        this.secretForm = { ...this.secretForm, [event.target.dataset.field]: typed };
    }

    /* Selecting the mask on focus means the first keystroke replaces it instead of landing inside it. */
    handleSecretFocus(event) {
        if (event.target.value.includes(SECRET_MASK_CHAR)) {
            event.target.select();
        }
    }

    /*
     * Showing means fetching: the stored values are not in the page until the eye is clicked, and they
     * are dropped again when it is clicked back. A gateway whose keys live only in the encrypted store
     * cannot return them, so for that one the eye shows what was typed and says why nothing else appears.
     */
    async handleToggleSecretVisibility() {
        if (this.secretsVisible) {
            this.secretsVisible = false;
            this.revealedSecrets = {};
            return;
        }
        this.revealedSecrets = {};
        this.secretsVisible = true;
        const status = this.credentialStatus || {};
        const hasStored = status.hasApiKey || status.hasSecretKey || status.hasWebhookSecret || status.hasSignatureKey;
        if (!hasStored) {
            return;
        }
        try {
            const values = await revealStoredCredentials({
                gatewayName: this.selectedGateway,
                environment: this.gatewayEnv
            });
            this.revealedSecrets = values || {};
            if (Object.keys(this.revealedSecrets).length === 0) {
                this.notice =
                    "This gateway's keys are held in Salesforce's encrypted store, which never returns them. " +
                    'Type a new value to replace one.';
            }
        } catch (e) {
            this.secretsVisible = false;
            this.error = this.readError(e);
        }
    }

    /*
     * The one place the saveCredentials Apex call is built. handleSaveGateway and
     * handleTestCurrent both fire it - there is no dedicated save button in the vault any more,
     * so whichever of those the admin actually clicks is what has to carry a typed key out.
     */
    saveSecretsCall() {
        const c = this.currentConnection;
        return saveCredentials({
            connectionId: c ? c.id : null,
            gatewayName: this.selectedGateway,
            environment: this.gatewayEnv,
            apiKey: this.secretForm.apiKey || null,
            secretKey: this.secretForm.secretKey || null,
            webhookSecret: this.secretForm.webhookSecret || null,
            signatureKey: this.secretForm.signatureKey || null
        });
    }

    async handleClearSecrets() {
        await this.run(
            clearCredentials({ gatewayName: this.selectedGateway, environment: this.gatewayEnv }),
            'Stored keys removed.',
            [this._wiredCredStatus, this._wiredGateways, this._wiredState]
        );
        this.secretForm = {};
        this.secretsVisible = false;
    }

    // ---------------------------------------------------------------- object mapping

    _wiredMappingRows;
    mappingForm;
    /* The object combobox's own state - what is typed, and whether the results panel is open. */
    objectSearchTerm = '';
    objectDropdownOpen = false;
    mappingAmountFields = [];
    mappingEmailFields = [];

    @wire(getMappings)
    wiredMappingRows(result) {
        this._wiredMappingRows = result;
    }

    @wire(getObjectOptions)
    wiredObjectOptions(result) {
        this._wiredObjectOptions = result;
    }
    _wiredObjectOptions;

    get allMappings() {
        return this._wiredMappingRows?.data || [];
    }

    get hasAnyMapping() {
        return this.allMappings.length > 0;
    }

    get mappingRows() {
        return this.allMappings.map((m) => ({
            ...m,
            rowCls: m.enabled ? 'pf-map-row' : 'pf-map-row pf-map-row-off',
            stateCls: m.enabled ? 'pf-badge pf-ok' : 'pf-badge',
            stateText: m.enabled ? 'Enabled' : 'Disabled',
            amountLabel: m.amountFieldLabel || m.amountField || 'no amount field',
            emailLabel: m.referenceFieldLabel || m.referenceField || 'no email field',
            expiryLabel: `Expiry ${m.linkValidDays || DEFAULT_LINK_VALID_DAYS} ${
                Number(m.linkValidDays || DEFAULT_LINK_VALID_DAYS) === 1 ? 'day' : 'days'
            }`
        }));
    }

    get mappingCountLabel() {
        const on = this.allMappings.filter((m) => m.enabled).length;
        return on === 0 ? 'None enabled' : `${on} enabled`;
    }
    get mappingCountCls() {
        return this.allMappings.some((m) => m.enabled) ? 'pf-badge pf-ok' : 'pf-badge';
    }

    get showMappingForm() {
        return !!this.mappingForm;
    }
    get mappingEditing() {
        return !!(this.mappingForm && this.mappingForm.developerName);
    }
    /* The developer name is derived from the object, so changing it on an edit would orphan the row. */
    get mappingObjectLocked() {
        return this.busy || this.mappingEditing;
    }
    get fieldsDisabled() {
        return this.busy || !(this.mappingForm && this.mappingForm.objectApiName);
    }
    get cannotSaveMapping() {
        return this.busy || !(this.mappingForm && this.mappingForm.objectApiName && this.mappingForm.amountField);
    }
    get mappingModalTitle() {
        return this.mappingEditing ? 'Edit object mapping' : 'Add object mapping';
    }
    get mappingModalSub() {
        return this.mappingEditing
            ? `Which field on ${this.mappingForm.objectApiName} holds the amount to charge`
            : 'Point an object at the field holding the amount to charge';
    }
    get saveMappingLabel() {
        if (this.busy) {
            return 'Saving…';
        }
        return this.mappingEditing ? 'Save changes' : 'Save mapping';
    }

    get objectOptions() {
        const chosen = this.mappingForm && this.mappingForm.objectApiName;
        return (this._wiredObjectOptions?.data || []).map((o) => ({ ...o, selected: o.apiName === chosen }));
    }

    /*
     * The object list runs into the hundreds once every standard object is offered, not just the
     * old curated handful - a plain <select> at that size is unusable, so this is a search-as-you-
     * type combobox instead. Capped at 60 rows for the same reason: a few keystrokes narrows it
     * long before there is any real need to render more.
     */
    get filteredObjectOptions() {
        const term = (this.objectSearchTerm || '').trim().toLowerCase();
        const all = this.objectOptions;
        const matches = term
            ? all.filter((o) => o.label.toLowerCase().includes(term) || o.apiName.toLowerCase().includes(term))
            : all;
        return matches.slice(0, 60).map((o) => ({
            ...o,
            css: o.selected ? 'pf-obj-option pf-is-selected' : 'pf-obj-option'
        }));
    }
    get hasFilteredObjectOptions() {
        return this.filteredObjectOptions.length > 0;
    }
    get objectDropdownClass() {
        return this.objectDropdownOpen ? 'pf-obj-panel pf-is-open' : 'pf-obj-panel';
    }
    get amountFieldOptions() {
        const chosen = this.mappingForm && this.mappingForm.amountField;
        return this.mappingAmountFields.map((f) => ({ ...f, selected: f.apiName === chosen }));
    }
    get emailFieldOptions() {
        const chosen = this.mappingForm && this.mappingForm.referenceField;
        return this.mappingEmailFields.map((f) => ({ ...f, selected: f.apiName === chosen }));
    }

    handleAddMapping() {
        this.mappingForm = {
            objectApiName: '',
            amountField: '',
            referenceField: '',
            linkValidDays: DEFAULT_LINK_VALID_DAYS
        };
        this.mappingAmountFields = [];
        this.mappingEmailFields = [];
        this.objectSearchTerm = '';
        this.objectDropdownOpen = false;
        this.notice = undefined;
        this.error = undefined;
    }

    handleCancelMapping() {
        this.mappingForm = undefined;
        this.mappingAmountFields = [];
        this.mappingEmailFields = [];
        this.objectSearchTerm = '';
        this.objectDropdownOpen = false;
    }

    /**
     * The scrim closes the modal on click so the backdrop itself is dismissable - but the modal
     * card now lives inside the scrim (see payforceConfigHub.html) so that flexbox can center it
     * reliably. Without this, a click anywhere on the card's own background (its padding, the gap
     * between fields) would bubble up to the scrim's onclick and close the modal under the payer's
     * cursor.
     */
    handleMappingCardClick(event) {
        event.stopPropagation();
    }

    async handleEditMapping(event) {
        const name = event.currentTarget.dataset.name;
        const row = this.allMappings.find((m) => m.developerName === name);
        if (!row) {
            return;
        }
        this.mappingForm = {
            developerName: row.developerName,
            objectApiName: row.objectApiName,
            amountField: row.amountField || '',
            referenceField: row.referenceField || '',
            linkValidDays: String(row.linkValidDays || DEFAULT_LINK_VALID_DAYS)
        };
        this.objectSearchTerm = row.objectLabel || row.objectApiName;
        this.objectDropdownOpen = false;
        await this.loadMappingFields(row.objectApiName);
    }

    handleObjectSearchInput(event) {
        this.objectSearchTerm = event.target.value;
        this.objectDropdownOpen = true;
    }

    /* Selects what is already typed so the next keystroke replaces it rather than appending to it. */
    handleObjectSearchFocus(event) {
        this.objectDropdownOpen = true;
        event.target.select();
    }

    /*
     * mousedown on the option below fires before this blur does, so a click there is never lost to
     * an early close. Leaving the box on unmatched, half-typed text reads as a chosen object that
     * is not - snapping back to whatever is actually selected (or blank) is what the field says.
     */
    handleObjectSearchBlur() {
        this.objectDropdownOpen = false;
        const chosen = this.objectOptions.find(
            (o) => o.apiName === (this.mappingForm && this.mappingForm.objectApiName)
        );
        this.objectSearchTerm = chosen ? chosen.label : '';
    }

    async handleSelectObjectOption(event) {
        event.preventDefault();
        const objectApiName = event.currentTarget.dataset.apiName;
        const chosen = this.objectOptions.find((o) => o.apiName === objectApiName);
        this.objectSearchTerm = chosen ? chosen.label : objectApiName;
        this.objectDropdownOpen = false;
        // The old field choices belong to the old object; keeping them would let an admin save a
        // mapping pointing at a field that does not exist on the object they just picked.
        this.mappingForm = { ...this.mappingForm, objectApiName, amountField: '', referenceField: '' };
        await this.loadMappingFields(objectApiName);
    }

    handleMappingAmount(event) {
        this.mappingForm = { ...this.mappingForm, amountField: event.target.value };
    }
    handleMappingEmail(event) {
        this.mappingForm = { ...this.mappingForm, referenceField: event.target.value };
    }
    handleMappingLinkDays(event) {
        this.mappingForm = { ...this.mappingForm, linkValidDays: event.target.value };
    }

    /* The window is chosen per mapping, so each object can expire its links on its own schedule. */
    get linkValidityOptions() {
        const chosen = String((this.mappingForm && this.mappingForm.linkValidDays) || DEFAULT_LINK_VALID_DAYS);
        return LINK_VALIDITY_CHOICES.map((days) => ({
            value: String(days),
            label: days === 1 ? '1 day' : `${days} days`,
            selected: String(days) === chosen
        }));
    }

    async loadMappingFields(objectApiName) {
        if (!objectApiName) {
            this.mappingAmountFields = [];
            this.mappingEmailFields = [];
            return;
        }
        try {
            const [amounts, emails] = await Promise.all([
                getAmountFields({ objectApiName }),
                getEmailFields({ objectApiName })
            ]);
            this.mappingAmountFields = amounts || [];
            this.mappingEmailFields = emails || [];
        } catch (e) {
            this.error = this.readError(e);
        }
    }

    async handleSaveMapping() {
        const form = this.mappingForm;
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const result = await saveMappingWithLinkValidity({
                developerName: form.developerName || null,
                objectApiName: form.objectApiName,
                amountField: form.amountField,
                referenceField: form.referenceField || null,
                enabled: true,
                linkValidDays: Number(form.linkValidDays || DEFAULT_LINK_VALID_DAYS)
            });
            this.notice = result.message;
            this.mappingForm = undefined;
            await this.settleAndRefreshMappings();
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    async handleDeleteMapping(event) {
        const developerName = event.currentTarget.dataset.name;
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const result = await deleteMapping({ developerName });
            this.notice = result.message;
            await this.settleAndRefreshMappings();
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    async handleEnableMapping(event) {
        const developerName = event.currentTarget.dataset.name;
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const result = await enableMapping({ developerName });
            this.notice = result.message;
            await this.settleAndRefreshMappings();
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    /* The row exists the moment the save returns, so the list can be read straight away. */
    settleAndRefreshMappings() {
        return Promise.all(
            [this._wiredMappingRows, this._wiredMappings, this._wiredState]
                .filter(Boolean)
                .map((w) => refreshApex(w))
        );
    }

    // ---------------------------------------------------------------- step 2: site

    get siteRecord() {
        const rows = this._wiredSites?.data || [];
        return rows.length ? rows[0] : null;
    }
    siteValue(field, fallback) {
        if (this.siteForm[field] !== undefined) {
            return this.siteForm[field];
        }
        const r = this.siteRecord;
        return (r && r[fallback]) || '';
    }
    get siteNameValue() {
        return this.siteValue('siteName', 'siteName');
    }
    get siteUrlValue() {
        return this.siteValue('siteUrl', 'siteUrl');
    }
    get experienceSiteValue() {
        return this.siteValue('experienceSiteName', 'experienceSiteName');
    }
    /*
     * Business profile and currency live on Merchant__c, not on the site record, so they are
     * held in their own form and saved by their own call. The site step is simply where an
     * admin expects to find them.
     */
    profileForm = {};

    handleProfileField(event) {
        this.profileForm = { ...this.profileForm, [event.target.dataset.field]: event.target.value };
    }

    get merchantRecord() {
        return (this.merchants || []).find((x) => x.id === this.merchantId);
    }

    get businessProfileValue() {
        if (this.profileForm.businessName !== undefined) {
            return this.profileForm.businessName;
        }
        const m = this.merchantRecord;
        return m ? m.name : '';
    }

    get currencyValue() {
        if (this.profileForm.currencyCode !== undefined) {
            return this.profileForm.currencyCode;
        }
        const m = this.merchantRecord;
        return m ? m.currencyCode : '';
    }

    get currencyOptions() {
        const current = this.currencyValue;
        return (this.currencyChoices || []).map((v) => ({ value: v, label: v, selected: v === current }));
    }
    get siteStatusOptions() {
        const current = this.siteForm.status !== undefined
            ? this.siteForm.status
            : this.siteRecord && this.siteRecord.isActive
            ? 'Active'
            : 'Inactive';
        return ['Active', 'Inactive'].map((v) => ({ value: v, label: v, selected: v === current }));
    }
    get siteButtonLabel() {
        return this.siteRecord ? 'Save & Continue' : 'Create Site';
    }

    handleSiteField(event) {
        this.siteForm = { ...this.siteForm, [event.target.dataset.field]: event.target.value };
    }

    async handleSaveSite() {
        const r = this.siteRecord;
        /* A site with no status yet is being created, and a site being created is meant to work. */
        const status = this.siteForm.status !== undefined ? this.siteForm.status : 'Active';
        await this.run(
            saveSiteConfiguration2({
                recordId: r ? r.id : null,
                merchantId: this.merchantId,
                siteName: this.siteNameValue,
                siteUrl: this.siteUrlValue,
                experienceSiteName: this.experienceSiteValue,
                isActive: status === 'Active'
            }),
            'Site configuration saved.',
            [this._wiredSites, this._wiredState]
        );
        if (this.error) {
            return;
        }
        this.siteForm = {};

        /*
         * The business profile is a second record, so it is a second call. It runs only when the
         * admin actually changed one of its two fields - saving a site should not rewrite the
         * merchant every time.
         */
        if (this.profileForm.businessName !== undefined || this.profileForm.currencyCode !== undefined) {
            try {
                await saveMerchantProfile({
                    merchantId: this.merchantId,
                    businessName: this.businessProfileValue,
                    currencyCode: this.currencyValue
                });
                this.profileForm = {};
                await refreshApex(this._wiredMerchants);
                this.notice = 'Site configuration and business profile saved.';
            } catch (e) {
                this.error = this.readError(e);
            }
        }
    }

    // ---------------------------------------------------------------- step 3: permissions

    get assignedUsers() {
        return (this._wiredAssigned?.data || []).map((r) => ({
            id: r.userId,
            name: r.name,
            username: r.username,
            initials: r.initials || initialsOf(r.name),
            isCurrentUser: r.isCurrentUser
        }));
    }
    get availableUsers() {
        return (this._wiredAvailable?.data || []).map((r) => ({
            id: r.userId,
            name: r.name,
            username: r.username,
            initials: r.initials || initialsOf(r.name)
        }));
    }
    /*
     * Every set is labelled "GatewayForce something", so the shared half is dropped from the rail.
     * Eight repetitions of a word that never varies carry nothing and eat the width the part that
     * does vary needs - which is what was truncating "Payment Link Creator" to "Payment Link C...".
     */
    get permissionSets() {
        return (this._wiredPermSets?.data || []).filter((p) => HUB_PERM_SETS.has(p.name)).map((p) => {
            const on = p.name === this.selectedPermSet;
            const held = p.assignmentCount || 0;
            return {
                ...p,
                selected: on,
                shortLabel: (p.label || '').replace(/^GatewayForce\s+/i, '') || p.label,
                cls: on ? 'pf-perm-row pf-perm-row-on' : 'pf-perm-row',
                /* Green only when somebody holds it, so the sets in use are findable at a glance. */
                countCls: held > 0 ? 'pf-perm-n pf-perm-n-on' : 'pf-perm-n'
            };
        });
    }

    get assignedCount() {
        return this.assignedUsers.length;
    }

    get assignedCountCls() {
        return this.assignedCount > 0 ? 'pf-perm-n pf-perm-n-on' : 'pf-perm-n';
    }

    get hasAvailableUsers() {
        return this.availableUsers.length > 0;
    }

    get hasPermissionSets() {
        return this.permissionSets.length > 0;
    }

    get selectedPermSetLabel() {
        const p = (this._wiredPermSets?.data || []).find((x) => x.name === this.selectedPermSet);
        return p ? p.label : 'Access';
    }

    get selectedPermSetDescription() {
        const p = (this._wiredPermSets?.data || []).find((x) => x.name === this.selectedPermSet);
        return (p && p.description) || '';
    }

    handlePickPermSet(event) {
        this.selectedPermSet = event.currentTarget.dataset.name;
        this.notice = undefined;
        this.error = undefined;
    }


    /*
     * The button sits on the person it acts on, so there is no selection to hold between a click
     * and an arrow. Select-then-move needed two clicks and a piece of state that could go stale
     * when the set changed underneath it.
     */
    async handleGrant(event) {
        await this.run(
            assignUser({ userId: event.currentTarget.dataset.id, permissionSetName: this.selectedPermSet }),
            `${this.selectedPermSetLabel} granted.`,
            [this._wiredAssigned, this._wiredAvailable, this._wiredPermSets, this._wiredState]
        );
    }

    async handleRevoke(event) {
        await this.run(
            unassignUser({ userId: event.currentTarget.dataset.id, permissionSetName: this.selectedPermSet }),
            `${this.selectedPermSetLabel} revoked.`,
            [this._wiredAssigned, this._wiredAvailable, this._wiredPermSets, this._wiredState]
        );
    }

    // ---------------------------------------------------------------- step 4: methods

    get methodCountLabel() {
        const rows = this.methods;
        const on = rows.filter((m) => m.isEnabled).length;
        const gateway = this.selectedGateway || 'This gateway';
        return `${gateway} supports ${rows.length} payment method${rows.length === 1 ? '' : 's'} · ${on} on`;
    }
    get enabledMethodNames() {
        const on = this.methods.filter((m) => m.isEnabled).map((m) => m.methodType);
        return on.length ? on.join(', ') : 'nothing yet';
    }

    /*
     * What the Portal Design live preview's method tabs actually show - whichever methods are
     * switched on back in Payment Methods Setup, not the three the prototype hardcoded. The first
     * one carries the "on" look, same as the prototype's Card tab, so the preview still reads as a
     * payer looking at the tab they landed on rather than an unstyled list.
     */
    get previewMethods() {
        const on = this.methods.filter((m) => m.isEnabled);
        return on.map((m, i) => ({
            key: m.methodType,
            label: m.methodType,
            cls: i === 0 ? 'pf-pv-method pf-pv-method-on' : 'pf-pv-method'
        }));
    }
    get hasPreviewMethods() {
        return this.previewMethods.length > 0;
    }

    // ---------------------------------------------------------------- payment type

    get paymentTypeCountLabel() {
        const rows = this.paymentTypes;
        const on = rows.filter((t) => t.isEnabled).length;
        return `${rows.length} payment type${rows.length === 1 ? '' : 's'} · ${on} on`;
    }


    // ------------------------------------------------------------------ handlers

    handleGroup(event) {
        const id = event.currentTarget.dataset.group;
        const group = GROUPS.find((g) => g.id === id);
        if (!group) {
            return;
        }
        this.activeGroup = id;
        this.stepIndex = group.steps[0];
        this.notice = undefined;
        this.error = undefined;
    }

    handleStep(event) {
        this.stepIndex = Number(event.currentTarget.dataset.index);
        this.notice = undefined;
        this.error = undefined;
    }


    async handleTest(event) {
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const result = await testConnection({ gatewayConnectionId: event.target.dataset.id });
            if (result.success) {
                this.notice = result.message;
            } else {
                this.error = result.message;
            }
            await refreshApex(this._wiredGateways);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    /*
     * The list is generated from what the gateway supports, so a row can name a method this
     * merchant has never used and which therefore has no record behind it yet. That is why the
     * write is keyed on the method type rather than on a record id.
     */
    async handleToggleMethod(event) {
        const el = event.currentTarget;
        const type = el.dataset.type;
        const on = el.dataset.next === 'true';
        await this.run(
            setMethodEnabled({ merchantId: this.merchantId, methodType: type, enabled: on }),
            `${type} ${on ? 'enabled' : 'disabled'}.`,
            [this._wiredMethods, this._wiredState]
        );
    }

    /*
     * Keyed on the request type rather than a record id, the same reasoning as
     * handleToggleMethod: the list comes from a fixed catalogue, so a type nobody has touched yet
     * has no row to point at until this first toggle creates one.
     */
    async handleTogglePaymentType(event) {
        const el = event.currentTarget;
        const type = el.dataset.type;
        const on = el.dataset.next === 'true';
        const unsupported = this.UNSUPPORTED_PAYMENT_TYPES_BY_GATEWAY[this.activeGatewayName] || new Set();
        if (on && unsupported.has(type)) {
            this.error = `This payment gateway does not support ${type}.`;
            return;
        }
        await this.run(
            setPaymentTypeEnabled({ merchantId: this.merchantId, requestType: type, enabled: on }),
            `${type} ${on ? 'enabled' : 'disabled'}.`,
            [this._wiredPaymentTypes]
        );
    }

    handleDesignField(event) {
        this.design = { ...this.design, [event.target.dataset.field]: event.target.value };
    }

    /*
     * Clears only the logo, so "remove" never behaves like a reset of the rest of the design.
     * hasLogo then flips false, which drops the preview img and falls back to the wordmark in
     * both the header and (now) the footer.
     */
    handleRemoveLogo() {
        this.design = { ...this.design, logoUrl: '' };
        this.notice = undefined;
        this.error = undefined;
    }

    /*
     * Reads the chosen file straight into a data URL, so the logo/background renders
     * immediately in the preview without needing a server round trip first. A 2MB cap
     * keeps the encoded string reasonable for a Long Text Area on the design record.
     */
    readImageFile(file, field) {
        /*
         * 90KB, not 2MB.
         *
         * An upload is read with readAsDataURL and stored as a data URI in a Long Text Area, which
         * caps at 131,072 characters. Base64 costs about a third on top of the file, so anything
         * over roughly 95KB cannot be stored at all - and the old 2MB limit let a merchant pick a
         * file the save would then reject with nothing useful to say. Better to refuse it here,
         * where the message can name the real limit and the alternative.
         */
        const MAX_BYTES = 90 * 1024;
        this.error = undefined;
        if (!file) {
            return;
        }
        if (!file.type || !file.type.startsWith('image/')) {
            this.error = 'Please choose an image file (PNG, JPG, SVG or WEBP).';
            return;
        }
        if (file.size > MAX_BYTES) {
            this.error =
                'That image is larger than 90KB, which is the most that can be stored on the ' +
                'configuration. Choose a smaller file, or host the image and paste its https ' +
                'address instead - a linked image has no size limit.';
            return;
        }
        const reader = new FileReader();
        reader.onload = () => {
            this.design = { ...this.design, [field]: reader.result };
        };
        reader.onerror = () => {
            this.error = 'Could not read that file. Please try again.';
        };
        reader.readAsDataURL(file);
    }

    handleLogoFile(event) {
        const file = event.target.files && event.target.files[0];
        this.readImageFile(file, 'logoUrl');
        event.target.value = '';
    }

    handleBackgroundFile(event) {
        const file = event.target.files && event.target.files[0];
        this.readImageFile(file, 'backgroundImageUrl');
        event.target.value = '';
    }

    handleRemoveBackground() {
        this.design = { ...this.design, backgroundImageUrl: '' };
        this.notice = undefined;
        this.error = undefined;
    }

    /*
     * Theme Mode used to record themeMode and stop there - a real field, but nothing on the
     * checkout surface ever read it, so Light/Dark visibly did nothing. It now also applies the
     * matching Light/Dark theme preset's own colours (handlePreset's exact colours, not a second
     * palette invented here), the same immediate, visible change clicking that preset button
     * already gives - Light/Dark reads as a live choice instead of a setting nothing acts on.
     */
    handleSegment(event) {
        const field = event.currentTarget.dataset.field;
        const value = event.currentTarget.dataset.value;
        this.design = { ...this.design, [field]: value };
        if (field === 'themeMode') {
            const preset = (this.presets || []).find((p) => p.id === (value === 'Dark' ? 'dark' : 'light'));
            if (preset) {
                this.design = {
                    ...this.design,
                    backgroundColor: preset.ground,
                    primaryColor: preset.card,
                    accentColor: preset.accent,
                    mutedColor: preset.muted,
                    theme: 'Custom'
                };
            }
        }
    }

    handleToggle(event) {
        const field = event.currentTarget.dataset.field;
        this.design = { ...this.design, [field]: !this.design[field] };
    }

    async handleResetDesign() {
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const restored = await resetPortalDesign({ merchantId: this.merchantId });
            this.design = { ...restored };
            this.adoptSavedOrder(restored);
            this.notice = 'Portal design reset to the shipped default.';
            await refreshApex(this._wiredState);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    handlePreset(event) {
        const preset = this.presets.find((p) => p.id === event.currentTarget.dataset.id);
        if (!preset) {
            return;
        }
        this.design = {
            ...this.design,
            backgroundColor: preset.ground,
            primaryColor: preset.card,
            accentColor: preset.accent,
            mutedColor: preset.muted,
            theme: preset.id === 'inverted' ? 'GatewayForce Default' : 'Custom'
        };
        this.notice = `${preset.label} applied. Save to keep it.`;
    }

    async handleSaveDesign() {
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            /*
             * themeTokens is derived output: the server computes it from the colours on the way
             * out and never reads it back. Sending the map returned by the wire straight back is
             * what the Aura parameter binder was rejecting, before the method body ever ran.
             */
            const design = { ...this.design, merchantId: this.merchantId };
            /* Derived output, recomputed from the colours on every read; nothing reads it back. */
            delete design.themeTokens;
            const saved = await savePortalDesign({ designJson: JSON.stringify(design) });
            this.design = { ...saved };
            this.adoptSavedOrder(saved);
            this.notice = 'Portal design saved.';
            await refreshApex(this._wiredState);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    async run(promise, successMessage, toRefresh) {
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            await promise;
            this.notice = successMessage;
            await Promise.all((toRefresh || []).filter(Boolean).map((w) => refreshApex(w)));
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busy = false;
        }
    }

    readError(error) {
        return (
            error?.body?.message || error?.body?.pageErrors?.[0]?.message || error?.message || 'Something went wrong.'
        );
    }
}

/* Title and the blue "why" line for each step, matching the prototype's wizardHeader. */
const PANELS = {
    gateway: {
        title: 'Connect Payment Gateway',
        why: 'Connect GatewayForce to your payment processor. The gateway authorizes and settles every transaction your customers make.'
    },
    site: {
        title: 'Configure Your Site',
        why: 'The site configuration holds the Experience Cloud site your payers land on, and whether guest and community users may reach the checkout.'
    },
    permissions: {
        title: 'Profiles & Permissions',
        why: 'GatewayForce access is granted through one permission set. Guest payers need nothing assigned to them; the link token is their credential.'
    },
    methods: {
        title: 'Choose Payment Methods',
        why: 'Only enabled methods appear at checkout. Disable one and it disappears from the payer view immediately, with no redeploy.'
    },
    component: {
        title: 'Configure Payment Component',
        why: 'Place payment actions directly on Salesforce record pages.',
        sfContext: 'Salesforce · Lightning App Builder · Record Page'
    },
    checkout: {
        title: 'Checkout Preview',
        why: 'The Checkout tab renders the real payer experience against a live payment link, using whatever branding Portal Design has saved.'
    },
    testpayment: {
        title: 'Take a Test Payment',
        why: 'A sandbox charge proves the whole chain end to end: link, gateway, token, and the Payment record it writes back.'
    },
    transaction: {
        title: 'Review the Transaction Record',
        why: 'Every attempt writes a Payment record carrying the gateway token and response code. No card number is stored at any point.'
    },
    raiseissue: {
        title: 'Raise an Issue',
        why: 'A payer or an agent can open a Case against a payment. The Case links back to the Payment so support sees the full picture.'
    },
    reports: {
        title: 'Reports & Analytics',
        why: 'The Dashboard, Transactions and Settlements views read the same records, so what you report on is what actually happened.'
    },
    golive: {
        title: 'Go Live',
        why: 'Going live means switching the active gateway connection to the Live environment. Everything below has to be true first.'
    },
    portaldesign: {
        title: 'Portal Design',
        why: 'These colours are written into the checkout at render time. The preview beside the form is the payer view, not the console.'
    }
};