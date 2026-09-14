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
import getReferenceFields from '@salesforce/apex/PayForceObjectMappingService.getReferenceFields';
import saveMapping from '@salesforce/apex/PayForceObjectMappingService.saveMapping';
import disableMapping from '@salesforce/apex/PayForceObjectMappingService.disableMapping';
import getCredentialStatus from '@salesforce/apex/PayForceCredentialService.getCredentialStatus';
import saveCredentials from '@salesforce/apex/PayForceCredentialService.saveCredentials';
import clearCredentials from '@salesforce/apex/PayForceCredentialService.clearCredentials';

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
    error;
    notice;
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
        const env = live.environment === 'Live' ? 'Production' : 'Sandbox';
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
        return this.busy || !this.selectedGateway || !this.gatewayNameValue;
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
        return this.isLiveEnvironment ? 'Production' : 'Sandbox';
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

    get paymentTypes() {
        return (this._wiredPaymentTypes?.data || []).map((t) => ({
            ...t,
            key: t.requestType,
            toggleCls: t.isEnabled ? 'pf-toggle pf-toggle-on' : 'pf-toggle',
            toggleLabel: t.isEnabled ? `Turn ${t.requestType} off` : `Turn ${t.requestType} on`,
            nextState: t.isEnabled ? 'false' : 'true'
        }));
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

    /* Order of the top-level blocks and the rows inside the payment card, both user-arrangeable. */
    previewSectionOrder = ['header', 'card', 'footer'];
    cardRowOrder = ['merchant', 'amount', 'customer', 'methods', 'cardnumber', 'expiry', 'name', 'button', 'disclaimer'];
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
        return [
            { key: 'Stripe', name: 'Stripe', icon: 'wallet' },
            { key: 'Authorize.Net', name: 'Authorize.net', icon: 'shield' },
            { key: 'PayPal', name: 'PayPal', icon: 'wallet' },
            { key: 'Braintree', name: 'Braintree', icon: 'bank' },
            { key: 'Adyen', name: 'Adyen', icon: 'plug' },
            { key: 'Square', name: 'Square', icon: 'receipt' },
            { key: 'Razorpay', name: 'Razorpay', icon: 'bank' }
        ];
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
            { key: 'env', label: 'Environment', value: this.isSandbox ? 'Sandbox' : 'Production' },
            { key: 'name', label: 'Connection name', value: this.gatewayNameValue || '—' },
            { key: 'acct', label: 'Merchant account ID', value: this.merchantAccountValue || '—' },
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
        return this.isSandbox ? 'Sandbox credentials' : 'Production credentials';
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
    get canTestConnection() {
        return !this.currentConnection || this.busy;
    }

    get showGatewayForm() {
        return this.showGateway && !!this.selectedGateway;
    }

    /** The bar exists for actions. A step with none does not get one. */
    get showFooter() {
        return this.showGatewayForm || this.showSite || this.showPortal;
    }

    /*
     * Configuring an environment does not make it the one that takes money - the single active
     * gateway rule means exactly one connection per merchant is live. This is the control that
     * switches which, and it only appears once the environment has a key, because going live on
     * an environment the gateway would reject is not a thing to offer.
     */
    get canGoLive() {
        const c = this.currentConnection;
        const s = this.credentialStatus;
        return !!c && !c.isActive && !!(s && s.isConfigured);
    }

    get goLiveLabel() {
        return this.isSandbox ? 'Make Sandbox live' : 'Make Production live';
    }

    async handleGoLive() {
        const c = this.currentConnection;
        if (!c) {
            return;
        }
        await this.run(
            activateGateway({ gatewayConnectionId: c.id }),
            `${this.isSandbox ? 'Sandbox' : 'Production'} is now the live environment. Payments go here from now on.`,
            [this._wiredGateways, this._wiredState]
        );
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
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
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

    /* A key typed for one gateway must never carry over to the next. */
    resetSecretEntry() {
        this.secretForm = {};
        this.secretsVisible = false;
        this.credentialStatus = undefined;
    }

    handleGatewayField(event) {
        this.gatewayForm = { ...this.gatewayForm, [event.target.dataset.field]: event.target.value };
    }

    /*
     * Save now covers the vault too - there is no separate button down in Keys & secrets any
     * more, so whatever is typed there has to go out in the same request as the connection
     * fields, or a key typed here and "Save" clicked would silently vanish with nothing stored.
     */
    async handleSaveGateway() {
        const c = this.currentConnection;
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            await saveGatewayConnection({
                recordId: c ? c.id : null,
                merchantId: this.merchantId,
                name: this.gatewayNameValue,
                gatewayName: this.selectedGateway,
                environment: this.gatewayEnv,
                merchantAccountId: this.merchantAccountValue,
                namedCredential: this.namedCredentialValue
            });
            const savingSecrets = this.typedSecretCount > 0;
            if (savingSecrets) {
                await this.saveSecretsCall();
                this.secretForm = {};
                this.secretsVisible = false;
            }
            this.notice = savingSecrets ? 'Gateway connection and keys saved.' : 'Gateway connection saved.';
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
     * Three keys the admin can type. Which ones a gateway actually wants differs, so the hint
     * names the real thing rather than pretending they are interchangeable.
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
        }
    ];

    _wiredCredStatus;
    credentialStatus;
    secretForm = {};
    secretsVisible = false;
    /* Closed until Sandbox or Production is clicked at least once for this connection. */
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
        return !!(s && (s.hasApiKey || s.hasSecretKey || s.hasWebhookSecret));
    }

    get secretsBadge() {
        const s = this.credentialStatus;
        if (s && !s.managed) {
            return { cls: 'pf-badge', text: 'Unmanaged' };
        }
        if (!this.hasStoredSecrets) {
            return { cls: 'pf-badge', text: 'No keys stored' };
        }
        const n = this.SECRET_SLOTS.filter((slot) => this.credentialStatus[slot.flag]).length;
        return { cls: 'pf-badge pf-ok', text: `${n} stored` };
    }

    /*
     * All three boxes are always offered, even for a Basic gateway like Stripe that only ever
     * reads the secret key - PayForceCredentialService.saveCredentials silently drops the other
     * two for those gateways, so the hint says so rather than letting a typed value vanish with
     * no explanation.
     */
    get credentialSlots() {
        const status = this.credentialStatus || {};
        const basic = status.credentialStyle === 'Basic';
        return this.SECRET_SLOTS.map((slot) => {
            const stored = status[slot.flag] === true;
            const unused = basic && slot.key !== 'secretKey';
            return {
                key: slot.key,
                inputId: slot.inputId,
                label: slot.label,
                hint: unused ? `${slot.hint} Not used by this gateway.` : slot.hint,
                value: this.secretForm[slot.key] || '',
                stateCls: stored ? 'pf-secret-state pf-secret-set' : 'pf-secret-state',
                stateText: stored ? 'Stored' : 'Not set',
                placeholder: stored ? 'Stored — retype to keep it' : 'Paste the value from your gateway'
            };
        });
    }

    get secretInputType() {
        return this.secretsVisible ? 'text' : 'password';
    }
    get secretToggleIcon() {
        return this.secretsVisible ? 'eyeOff' : 'eye';
    }
    get secretToggleLabel() {
        return this.secretsVisible ? 'Hide what you typed' : 'Show what you typed';
    }

    get credentialEndpoint() {
        const s = this.credentialStatus;
        return s && s.endpoint ? s.endpoint : 'the gateway endpoint';
    }

    get typedSecretCount() {
        return this.SECRET_SLOTS.filter((slot) => (this.secretForm[slot.key] || '').trim().length > 0).length;
    }

    handleSecretField(event) {
        this.secretForm = { ...this.secretForm, [event.target.dataset.field]: event.target.value };
    }

    handleToggleSecretVisibility() {
        this.secretsVisible = !this.secretsVisible;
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
            webhookSecret: this.secretForm.webhookSecret || null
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
    mappingAmountFields = [];
    mappingReferenceFields = [];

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
            amountLabel: m.amountField || 'no amount field'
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
    get amountFieldOptions() {
        const chosen = this.mappingForm && this.mappingForm.amountField;
        return this.mappingAmountFields.map((f) => ({ ...f, selected: f.apiName === chosen }));
    }
    get referenceFieldOptions() {
        const chosen = this.mappingForm && this.mappingForm.referenceField;
        return this.mappingReferenceFields.map((f) => ({ ...f, selected: f.apiName === chosen }));
    }

    handleAddMapping() {
        this.mappingForm = { objectApiName: '', amountField: '', referenceField: '' };
        this.mappingAmountFields = [];
        this.mappingReferenceFields = [];
        this.notice = undefined;
        this.error = undefined;
    }

    handleCancelMapping() {
        this.mappingForm = undefined;
        this.mappingAmountFields = [];
        this.mappingReferenceFields = [];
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
            referenceField: row.referenceField || ''
        };
        await this.loadMappingFields(row.objectApiName);
    }

    async handleMappingObject(event) {
        const objectApiName = event.target.value;
        // The old field choices belong to the old object; keeping them would let an admin save a
        // mapping pointing at a field that does not exist on the object they just picked.
        this.mappingForm = { ...this.mappingForm, objectApiName, amountField: '', referenceField: '' };
        await this.loadMappingFields(objectApiName);
    }

    handleMappingAmount(event) {
        this.mappingForm = { ...this.mappingForm, amountField: event.target.value };
    }
    handleMappingReference(event) {
        this.mappingForm = { ...this.mappingForm, referenceField: event.target.value };
    }

    async loadMappingFields(objectApiName) {
        if (!objectApiName) {
            this.mappingAmountFields = [];
            this.mappingReferenceFields = [];
            return;
        }
        try {
            const [amounts, references] = await Promise.all([
                getAmountFields({ objectApiName }),
                getReferenceFields({ objectApiName })
            ]);
            this.mappingAmountFields = amounts || [];
            this.mappingReferenceFields = references || [];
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
            const result = await saveMapping({
                developerName: form.developerName || null,
                objectApiName: form.objectApiName,
                amountField: form.amountField,
                referenceField: form.referenceField || null,
                enabled: true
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

    async handleDisableMapping(event) {
        const developerName = event.currentTarget.dataset.name;
        this.busy = true;
        this.error = undefined;
        this.notice = undefined;
        try {
            const result = await disableMapping({ developerName });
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
     * Five repetitions of a word that never varies carry nothing and eat the width the part that
     * does vary needs - which is what was truncating the longer labels mid-word.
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


    async handleActivate(event) {
        await this.run(activateGateway({ gatewayConnectionId: event.target.dataset.id }), 'Gateway activated.', [
            this._wiredGateways,
            this._wiredState
        ]);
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
        const MAX_BYTES = 2 * 1024 * 1024;
        this.error = undefined;
        if (!file) {
            return;
        }
        if (!file.type || !file.type.startsWith('image/')) {
            this.error = 'Please choose an image file (PNG, JPG, SVG or WEBP).';
            return;
        }
        if (file.size > MAX_BYTES) {
            this.error = 'That image is larger than 2MB. Please choose a smaller file.';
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

    handleSegment(event) {
        const field = event.currentTarget.dataset.field;
        this.design = { ...this.design, [field]: event.currentTarget.dataset.value };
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