import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getPermissionSets from '@salesforce/apex/PayForceRolesController.getPermissionSets';
import getAssignments from '@salesforce/apex/PayForceRolesController.getAssignments';
import getAssignableUsers from '@salesforce/apex/PayForceRolesController.getAssignableUsers';
import getProfileSummary from '@salesforce/apex/PayForceRolesController.getProfileSummary';
import assign from '@salesforce/apex/PayForceRolesController.assign';
import unassign from '@salesforce/apex/PayForceRolesController.unassign';

const DEFAULT_SET = 'PayForce_Full_Access';
const SEARCH_DEBOUNCE_MS = 350;

export default class PayforceRoles extends LightningElement {
    permissionSetName = DEFAULT_SET;
    userSearch = '';

    permissionSets = [];
    profiles = [];
    error;
    notice;
    busyId;
    assignmentsLoaded = false;

    _wiredAssignments;
    _wiredCandidates;
    _debounce;

    @wire(getPermissionSets)
    wiredSets({ data, error }) {
        if (data) {
            this.permissionSets = data;
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    @wire(getAssignments, { permissionSetName: '$permissionSetName' })
    wiredAssignments(result) {
        this._wiredAssignments = result;
        if (result.data || result.error) {
            this.assignmentsLoaded = true;
        }
        if (result.error) {
            this.error = this.readError(result.error);
        }
    }

    @wire(getAssignableUsers, { searchTerm: '$userSearch', permissionSetName: '$permissionSetName' })
    wiredCandidates(result) {
        this._wiredCandidates = result;
        if (result.error) {
            this.error = this.readError(result.error);
        }
    }

    @wire(getProfileSummary)
    wiredProfiles({ data, error }) {
        if (data) {
            this.profiles = data;
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    // ------------------------------------------------------------------ derived

    get isLoading() {
        return !this.assignmentsLoaded;
    }

    get setOptions() {
        return (this.permissionSets || []).map((s) => ({
            value: s.name,
            label: `${s.label} (${s.assignmentCount})`
        }));
    }

    get assignments() {
        const rows = this._wiredAssignments?.data || [];
        return rows.map((r) => ({
            ...r,
            statusText: r.isActive ? 'Active' : 'Inactive',
            statusTone: r.isActive ? 'pf-badge pf-ok' : 'pf-badge pf-danger',
            busy: this.busyId === r.userId,
            cannotRemove: r.isCurrentUser || this.busyId === r.userId,
            removeTitle: r.isCurrentUser ? 'You cannot remove your own access' : 'Revoke access'
        }));
    }

    get hasAssignments() {
        return this.assignments.length > 0;
    }

    get candidates() {
        const rows = this._wiredCandidates?.data || [];
        return rows.map((r) => ({ ...r, busy: this.busyId === r.userId }));
    }

    get hasCandidates() {
        return this.candidates.length > 0;
    }

    get profileRows() {
        return (this.profiles || []).map((p) => ({
            key: p.profileName || 'none',
            label: p.profileName || 'No profile',
            count: p.userCount
        }));
    }

    get hasProfiles() {
        return this.profileRows.length > 0;
    }

    // ------------------------------------------------------------------ handlers

    handleSetChange(event) {
        this.permissionSetName = event.target.value;
        this.notice = undefined;
        this.error = undefined;
    }

    handleUserSearch(event) {
        const value = event.target.value;
        window.clearTimeout(this._debounce);
        this._debounce = window.setTimeout(() => {
            this.userSearch = value;
        }, SEARCH_DEBOUNCE_MS);
    }

    async handleAssign(event) {
        const userId = event.target.dataset.id;
        const name = event.target.dataset.name;
        this.busyId = userId;
        this.error = undefined;
        this.notice = undefined;
        try {
            await assign({ userId, permissionSetName: this.permissionSetName });
            this.notice = `${name} now has ${this.permissionSetName}.`;
            await Promise.all([refreshApex(this._wiredAssignments), refreshApex(this._wiredCandidates)]);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busyId = undefined;
        }
    }

    async handleUnassign(event) {
        const userId = event.target.dataset.id;
        const name = event.target.dataset.name;
        this.busyId = userId;
        this.error = undefined;
        this.notice = undefined;
        try {
            await unassign({ userId, permissionSetName: this.permissionSetName });
            this.notice = `${name} no longer has ${this.permissionSetName}.`;
            await Promise.all([refreshApex(this._wiredAssignments), refreshApex(this._wiredCandidates)]);
        } catch (e) {
            this.error = this.readError(e);
        } finally {
            this.busyId = undefined;
        }
    }

    disconnectedCallback() {
        window.clearTimeout(this._debounce);
    }

    readError(error) {
        return (
            error?.body?.message ||
            error?.body?.pageErrors?.[0]?.message ||
            error?.message ||
            'Something went wrong loading roles.'
        );
    }
}