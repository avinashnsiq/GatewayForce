import { LightningElement, track } from 'lwc';

/**
 * payforceConsole
 * ---------------
 * The application shell: a white Paper Rail sidebar and a view router. One Lightning tab hosts this, and
 * every screen lives inside it — which is what makes the deployed app look like one product rather
 * than like seven unrelated Salesforce tabs.
 *
 * There is no topbar. Each view already opens with its own heading, so a second bar repeating the
 * view name only cost vertical space. The hamburger survives on its own because the sidebar goes
 * off-canvas under 900px and nothing else can bring it back.
 *
 * The sidebar collapse state is deliberately not persisted. It is a per-session preference and
 * writing it to a record for one boolean is not worth a round trip.
 */

const VIEWS = [
    { id: 'dashboard', label: 'Dashboard', icon: 'gauge', group: 'Overview' },
    { id: 'transactions', label: 'Transactions', icon: 'receipt', group: 'Payments' },
    { id: 'refunds', label: 'Refunds', icon: 'rotateLeft', group: 'Payments' },
    { id: 'settlements', label: 'Settlements', icon: 'bank', group: 'Payments' },
    { id: 'roles', label: 'User Roles & Profiles', icon: 'users', group: 'Payments' },
    { id: 'config', label: 'Configuration Hub', icon: 'sliders', group: 'Setup' }
];

/*
 * Where the last visit left off. localStorage rather than sessionStorage because closing the tab
 * and coming back tomorrow is the same intent as reloading: carry on where you were.
 */
const VIEW_KEY = 'gatewayforce.console.view';

/** Reads a remembered value, tolerating a browser that refuses storage entirely. */
function remembered(key) {
    try {
        return window.localStorage.getItem(key);
    } catch (e) {
        return null;
    }
}

function remember(key, value) {
    try {
        window.localStorage.setItem(key, value);
    } catch (e) {
        // Private browsing, a full quota, a policy. Losing the memory is not worth an error.
    }
}

export default class PayforceConsole extends LightningElement {
    @track activeView = 'dashboard';
    collapsed = false;
    mobileOpen = false;

    // ------------------------------------------------------------------ nav model

    get navGroups() {
        const order = ['Overview', 'Payments', 'Setup'];
        return order.map((group) => ({
            key: group,
            label: group,
            items: VIEWS.filter((v) => v.group === group).map((v) => ({
                ...v,
                cls: v.id === this.activeView ? 'pf-nav-item pf-nav-active' : 'pf-nav-item'
            }))
        }));
    }

    get shellClass() {
        return this.collapsed ? 'pf-shell pf-shell-collapsed' : 'pf-shell';
    }

    get sidebarClass() {
        let cls = 'pf-sidebar';
        if (this.collapsed) {
            cls += ' pf-collapsed';
        }
        if (this.mobileOpen) {
            cls += ' pf-mobile-open';
        }
        return cls;
    }

    get scrimClass() {
        return this.mobileOpen ? 'pf-scrim pf-scrim-on' : 'pf-scrim';
    }

    get collapseLabel() {
        return this.collapsed ? 'Expand sidebar' : 'Collapse sidebar';
    }

    get isDashboard() {
        return this.activeView === 'dashboard';
    }
    get isTransactions() {
        return this.activeView === 'transactions';
    }
    get isRefunds() {
        return this.activeView === 'refunds';
    }
    get isSettlements() {
        return this.activeView === 'settlements';
    }
    get isRoles() {
        return this.activeView === 'roles';
    }
    get isConfig() {
        return this.activeView === 'config';
    }

    // ------------------------------------------------------------------ handlers

    handleNav(event) {
        this.activeView = event.currentTarget.dataset.view;
        this.mobileOpen = false;
        remember(VIEW_KEY, this.activeView);
    }

    /*
     * Restore the last view. Validated against VIEWS rather than trusted: a stored id from a build
     * where that view still existed would otherwise render an empty shell with no way back.
     */
    connectedCallback() {
        const saved = remembered(VIEW_KEY);
        if (saved && VIEWS.some((v) => v.id === saved)) {
            this.activeView = saved;
        }
    }

    /* A mounted view asking the shell to route somewhere, for example the dashboard's shortcut. */
    handleViewChange(event) {
        const view = event.detail && event.detail.view;
        if (VIEWS.some((v) => v.id === view)) {
            this.activeView = view;
            this.mobileOpen = false;
            remember(VIEW_KEY, view);
        }
    }

    handleNavKey(event) {
        if (event.key === 'Enter' || event.key === ' ') {
            event.preventDefault();
            this.handleNav(event);
        }
    }

    toggleCollapse() {
        this.collapsed = !this.collapsed;
    }

    toggleMobile() {
        this.mobileOpen = !this.mobileOpen;
    }

    closeMobile() {
        this.mobileOpen = false;
    }
}