import { LightningElement, wire } from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import { getRecord, getFieldValue } from 'lightning/uiRecordApi';
import USER_ID from '@salesforce/user/Id';
import FIRST_NAME from '@salesforce/schema/User.FirstName';

import getKpis from '@salesforce/apex/PayForceDashboardController.getKpis';
import getRevenueTrend from '@salesforce/apex/PayForceDashboardController.getRevenueTrend';
import getMethodBreakdown from '@salesforce/apex/PayForceDashboardController.getMethodBreakdown';
import getActivityFeed from '@salesforce/apex/PayForceDashboardController.getActivityFeed';

/* Where the two navigating tiles go. Namespaced, because these tabs deploy into GatewayForce. */
const QUICK_TABS = {
    txn: 'GatewayForce__PayForce_Transactions',
    refund: 'GatewayForce__PayForce_Refunds'
};

/* One CSV cell: quoted only when it would otherwise break the row. */
function csvCell(value) {
    const text = value === null || value === undefined ? '' : String(value);
    return /[",\r\n]/.test(text) ? '"' + text.replace(/"/g, '""') + '"' : text;
}

const TREND_DAYS = 14;
const FEED_SIZE = 6;

/* Area chart geometry, drawn as plain SVG. Chart.js is a CDN script and Lightning blocks it. */
const CW = 900;
const CH = 300;
const PAD_L = 52;
const PAD_R = 12;
const PAD_T = 14;
const PAD_B = 30;

/* Donut geometry. Segments are dash offsets on one circle, which needs no arc maths. */
const DONUT_R = 62;
const DONUT_STROKE = 26;
const DONUT_C = 2 * Math.PI * DONUT_R;

const SLICE_COLOURS = ['#0176D3', '#04763F', '#6B4FBB', '#A15C00', '#1B96FF', '#BA0517'];

const ACTIVITY_ICON = {
    payment: { icon: 'wallet', tone: 'pf-i-green' },
    refund: { icon: 'rotateLeft', tone: 'pf-i-amber' },
    webhook: { icon: 'plug', tone: 'pf-i-blue' },
    settlement: { icon: 'bank', tone: 'pf-i-violet' },
    dispute: { icon: 'alert', tone: 'pf-i-red' }
};

export default class PayforceDashboard extends NavigationMixin(LightningElement) {
    kpis;
    trend = [];
    methods = [];
    activity = [];
    error;
    firstName;

    kpisLoaded = false;
    trendLoaded = false;

    @wire(getRecord, { recordId: USER_ID, fields: [FIRST_NAME] })
    wiredUser({ data }) {
        if (data) {
            this.firstName = getFieldValue(data, FIRST_NAME);
        }
    }

    @wire(getKpis)
    wiredKpis({ data, error }) {
        if (data) {
            this.kpis = data;
            this.error = undefined;
        } else if (error) {
            this.error = this.readError(error);
        }
        this.kpisLoaded = true;
    }

    @wire(getRevenueTrend, { days: TREND_DAYS })
    wiredTrend({ data, error }) {
        if (data) {
            this.trend = data;
        } else if (error) {
            this.error = this.readError(error);
        }
        this.trendLoaded = true;
    }

    @wire(getMethodBreakdown)
    wiredMethods({ data, error }) {
        if (data) {
            this.methods = data;
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    @wire(getActivityFeed, { limitSize: FEED_SIZE })
    wiredActivity({ data, error }) {
        if (data) {
            this.activity = data;
        } else if (error) {
            this.error = this.readError(error);
        }
    }

    // ------------------------------------------------------------------ header

    get greeting() {
        return this.firstName ? `Welcome back, ${this.firstName}` : 'Welcome back';
    }

    get todayLabel() {
        return new Date().toLocaleDateString(undefined, {
            weekday: 'long',
            month: 'long',
            day: 'numeric'
        });
    }

    get isLoading() {
        return !this.kpisLoaded || !this.trendLoaded;
    }

    // ------------------------------------------------------------------ kpis

    get kpiTiles() {
        const k = this.kpis;
        if (!k) {
            return [];
        }
        return [
            {
                key: 'revenue',
                icon: 'wallet',
                tone: 'pf-kpi-icon pf-i-blue',
                label: 'Total Revenue',
                value: this.money(k.grossVolume),
                trend: this.trendFor(k.grossVolume),
                trendCls: 'pf-kpi-trend pf-up',
                trendIcon: 'arrowUp'
            },
            {
                key: 'txns',
                icon: 'receipt',
                tone: 'pf-kpi-icon pf-i-violet',
                label: 'Transactions',
                value: this.count(k.transactionCount),
                trend: `${this.count(k.transactionCount)} in 30 days`,
                trendCls: 'pf-kpi-trend',
                trendIcon: null
            },
            {
                key: 'refunds',
                icon: 'rotateLeft',
                tone: 'pf-kpi-icon pf-i-amber',
                label: 'Refunds Issued',
                value: this.count(k.refundCount),
                trend: this.money(k.refundedAmount),
                trendCls: 'pf-kpi-trend pf-down',
                trendIcon: 'arrowDown'
            },
            {
                key: 'rate',
                icon: 'chartLine',
                tone: 'pf-kpi-icon pf-i-green',
                label: 'Success Rate',
                value: k.successRate === null || k.successRate === undefined ? '—' : `${k.successRate}%`,
                trend: `${this.count(k.disputeCount)} disputes`,
                trendCls: 'pf-kpi-trend',
                trendIcon: null
            }
        ];
    }

    /** The prototype hardcodes a delta. Real deltas need a prior window, which the controller does
     *  not return, so this states the figure rather than inventing a percentage change. */
    trendFor(value) {
        return value ? 'last 30 days' : 'no volume yet';
    }

    // ------------------------------------------------------------------ area chart

    get chart() {
        const points = this.trend || [];
        if (!points.length) {
            return null;
        }
        const values = points.map((p) => Number(p.amount) || 0);
        const peak = Math.max(...values, 1);
        const niceMax = this.niceCeiling(peak);

        const plotW = CW - PAD_L - PAD_R;
        const plotH = CH - PAD_T - PAD_B;
        const stepX = points.length > 1 ? plotW / (points.length - 1) : 0;

        const xy = values.map((v, i) => ({
            x: PAD_L + i * stepX,
            y: PAD_T + plotH - (v / niceMax) * plotH
        }));

        const line = this.smoothPath(xy);
        const area = `${line} L ${xy[xy.length - 1].x} ${PAD_T + plotH} L ${xy[0].x} ${PAD_T + plotH} Z`;

        // Five horizontal gridlines, labelled in the same currency as the figures above.
        const rows = 5;
        const grid = [];
        for (let i = 0; i <= rows; i++) {
            const value = (niceMax / rows) * (rows - i);
            grid.push({
                key: `g${i}`,
                y: PAD_T + (plotH / rows) * i,
                label: this.compact(value),
                labelY: PAD_T + (plotH / rows) * i + 3
            });
        }

        const everyOther = points.length > 8;
        const ticks = points.map((p, i) => ({
            key: p.isoDate || `t${i}`,
            x: PAD_L + i * stepX,
            y: CH - 10,
            label: p.dayLabel,
            show: !everyOther || i % 2 === 0
        }));

        return {
            viewBox: `0 0 ${CW} ${CH}`,
            line,
            area,
            grid,
            ticks,
            gridX2: CW - PAD_R,
            gridX1: PAD_L
        };
    }

    get hasChart() {
        return this.chart !== null;
    }

    /** Catmull-Rom through the points, converted to cubic beziers — the same eased curve the
     *  prototype gets from Chart.js tension, without the library. */
    smoothPath(pts) {
        if (pts.length < 2) {
            return `M ${pts[0].x} ${pts[0].y}`;
        }
        let d = `M ${pts[0].x} ${pts[0].y}`;
        for (let i = 0; i < pts.length - 1; i++) {
            const p0 = pts[i - 1] || pts[i];
            const p1 = pts[i];
            const p2 = pts[i + 1];
            const p3 = pts[i + 2] || p2;
            const c1x = p1.x + (p2.x - p0.x) / 6;
            const c1y = p1.y + (p2.y - p0.y) / 6;
            const c2x = p2.x - (p3.x - p1.x) / 6;
            const c2y = p2.y - (p3.y - p1.y) / 6;
            d += ` C ${c1x.toFixed(2)} ${c1y.toFixed(2)}, ${c2x.toFixed(2)} ${c2y.toFixed(2)}, ${p2.x.toFixed(2)} ${p2.y.toFixed(2)}`;
        }
        return d;
    }

    niceCeiling(v) {
        const pow = Math.pow(10, Math.floor(Math.log10(v)));
        return Math.ceil(v / (pow / 2)) * (pow / 2);
    }

    // ------------------------------------------------------------------ donut

    get donut() {
        const rows = this.methods || [];
        if (!rows.length) {
            return null;
        }
        const total = rows.reduce((s, m) => s + (Number(m.amount) || 0), 0);
        if (total <= 0) {
            return null;
        }

        let offset = 0;
        const segments = rows.slice(0, 6).map((m, i) => {
            const share = (Number(m.amount) || 0) / total;
            const len = share * DONUT_C;
            const seg = {
                key: m.methodType || `m${i}`,
                colour: SLICE_COLOURS[i % SLICE_COLOURS.length],
                dash: `${len.toFixed(2)} ${(DONUT_C - len).toFixed(2)}`,
                offset: (-offset).toFixed(2)
            };
            offset += len;
            return seg;
        });

        return { segments, r: DONUT_R, stroke: DONUT_STROKE, cx: 90, cy: 90, viewBox: '0 0 180 180' };
    }

    get hasDonut() {
        return this.donut !== null;
    }

    get methodLegend() {
        const rows = this.methods || [];
        return rows.slice(0, 6).map((m, i) => ({
            key: m.methodType || `m${i}`,
            label: m.methodType || 'Unspecified',
            share: `${m.sharePercent === null || m.sharePercent === undefined ? 0 : m.sharePercent}%`,
            amount: this.money(m.amount),
            swatchStyle: `background:${SLICE_COLOURS[i % SLICE_COLOURS.length]}`
        }));
    }

    // ------------------------------------------------------------------ quick actions and activity

    /*
     * The four tiles. What each one does lives in handleQuickAction, next to the code that does
     * it - the old `view` property named a destination nothing ever read, and one of the four
     * named none at all.
     */
    get quickActions() {
        return [
            { key: 'link', icon: 'link', title: 'Create Payment Link', sub: 'Share a one-time link' },
            { key: 'txn', icon: 'receipt', title: 'View Transactions', sub: 'Browse recent activity' },
            { key: 'refund', icon: 'rotateLeft', title: 'Issue a Refund', sub: 'Return funds to a customer' },
            { key: 'export', icon: 'fileExport', title: 'Export Report', sub: 'Download as CSV' }
        ];
    }

    /* Open on the dashboard, with no record behind it: a link raised here is not about one deal. */
    linkModalOpen = false;

    /*
     * Explicitly null, not merely left off.
     *
     * An LWC wire whose reactive parameter is undefined never calls its adapter, so
     * payforceGenerateLink would sit on "Checking your setup..." for ever. null is a value, the
     * wire fires, and getLinkContext already handles a null record by skipping the source read.
     * Passing it from here rather than coercing inside that component keeps the record-page path
     * unchanged, where a brief undefined is what stops it flashing a record-less form first.
     */
    noSourceRecord = null;

    handleQuickAction(event) {
        const key = event.currentTarget.dataset.key;
        if (key === 'link') {
            this.linkModalOpen = true;
            return;
        }
        if (key === 'export') {
            this.exportReport();
            return;
        }
        const tab = QUICK_TABS[key];
        if (tab) {
            this[NavigationMixin.Navigate]({
                type: 'standard__navItemPage',
                attributes: { apiName: tab }
            });
        }
    }

    handleCloseLinkModal() {
        this.linkModalOpen = false;
    }

    /**
     * Writes the figures on screen out as a spreadsheet.
     *
     * Raw numbers, not the formatted strings the tiles show: "$1,250.00" is a label for a person
     * and a broken cell for a spreadsheet. The dates are the ISO ones for the same reason.
     */
    exportReport() {
        const k = this.kpis;
        if (!k) {
            this.error = 'The figures are still loading. Try again in a moment.';
            return;
        }

        const rows = [
            ['Metric', 'Value'],
            ['Gross volume', k.grossVolume],
            ['Net volume', k.netVolume],
            ['Transactions', k.transactionCount],
            ['Success rate (%)', k.successRate],
            ['Refunded amount', k.refundedAmount],
            ['Refunds', k.refundCount],
            ['Pending settlement', k.pendingSettlementAmount],
            ['Disputes', k.disputeCount],
            [],
            ['Date', 'Captured']
        ];
        (this.trend || []).forEach((point) => rows.push([point.isoDate, point.amount]));

        const csv = rows.map((row) => row.map(csvCell).join(',')).join('\r\n');
        const stamp = new Date().toISOString().slice(0, 10);
        this.download(`gatewayforce-report-${stamp}.csv`, csv);
    }

    /*
     * A detached anchor rather than URL.createObjectURL: blob URLs are sandboxed per-namespace
     * under Lightning Web Security, and a data URI needs no object to stay alive long enough to
     * be clicked.
     */
    download(filename, text) {
        try {
            const a = document.createElement('a');
            a.href = 'data:text/csv;charset=utf-8,' + encodeURIComponent(text);
            a.download = filename;
            a.style.display = 'none';
            document.body.appendChild(a);
            a.click();
            document.body.removeChild(a);
            this.error = undefined;
        } catch (e) {
            this.error = 'The report could not be downloaded in this browser.';
        }
    }

    get activityRows() {
        return (this.activity || []).map((a) => {
            const meta = ACTIVITY_ICON[a.iconKey] || ACTIVITY_ICON.payment;
            return {
                key: a.id,
                title: a.title,
                subtitle: a.subtitle,
                when: this.relative(a.occurredAt),
                icon: meta.icon,
                tone: `pf-activity-icon ${meta.tone}`
            };
        });
    }

    get hasActivity() {
        return this.activityRows.length > 0;
    }

    // ------------------------------------------------------------------ formatting

    money(value) {
        if (value === null || value === undefined) {
            return '—';
        }
        return new Intl.NumberFormat(undefined, {
            style: 'currency',
            currency: 'USD',
            maximumFractionDigits: 2
        }).format(Number(value));
    }

    compact(value) {
        const n = Number(value) || 0;
        if (n >= 1000) {
            return `$${(n / 1000).toFixed(n % 1000 === 0 ? 0 : 1)}k`;
        }
        return `$${Math.round(n)}`;
    }

    count(value) {
        if (value === null || value === undefined) {
            return '0';
        }
        return new Intl.NumberFormat().format(Number(value));
    }

    relative(iso) {
        if (!iso) {
            return '';
        }
        const mins = Math.round((Date.now() - new Date(iso).getTime()) / 60000);
        if (mins < 1) {
            return 'just now';
        }
        if (mins < 60) {
            return `${mins}m ago`;
        }
        const hours = Math.round(mins / 60);
        return hours < 24 ? `${hours}h ago` : `${Math.round(hours / 24)}d ago`;
    }

    readError(error) {
        return (
            error?.body?.message ||
            error?.body?.pageErrors?.[0]?.message ||
            error?.message ||
            'Something went wrong loading the dashboard.'
        );
    }

    /*
     * Every area is its own Lightning tab now, so there is no shell to ask - this navigates.
     *
     * The tab name carries the namespace because the org has one registered, and a navItemPage
     * resolves against the runtime API name rather than the one in source.
     */
    handleOpenConfig() {
        this[NavigationMixin.Navigate]({
            type: 'standard__navItemPage',
            attributes: { apiName: 'GatewayForce__PayForce_Config_Hub' }
        });
    }
}