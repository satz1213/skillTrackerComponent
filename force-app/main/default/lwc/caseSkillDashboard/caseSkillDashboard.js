import { LightningElement, api, wire } from "lwc";
import LOCALE from "@salesforce/i18n/locale";
import TIME_ZONE from "@salesforce/i18n/timeZone";
import getFilterOptions from "@salesforce/apex/CaseSkillDashboardController.getFilterOptions";
import getDashboard from "@salesforce/apex/CaseSkillDashboardController.getDashboard";
import getCaseHistory from "@salesforce/apex/CaseSkillDashboardController.getCaseHistory";

const DEFAULT_FIELDS = "Skill_Region__c,Skill_Priority__c";
const DAY_MS = 24 * 60 * 60 * 1000;

const RANGE_OPTIONS = [
  { label: "Last 7 days", value: "7" },
  { label: "Last 30 days", value: "30" },
  { label: "Last 90 days", value: "90" },
  { label: "Last 180 days", value: "180" },
  { label: "Last 365 days", value: "365" },
  { label: "Custom", value: "custom" }
];
const CHANGE_OPTIONS = [
  { label: "Any", value: "any" },
  { label: "Changed at least once", value: "changed" },
  { label: "Multiple changes (2+)", value: "multiple" },
  { label: "Never changed", value: "unchanged" }
];

const numberFormat = new Intl.NumberFormat(LOCALE);
const percentFormat = new Intl.NumberFormat(LOCALE, { style: "percent", maximumFractionDigits: 0 });
const longDayFormat = new Intl.DateTimeFormat(LOCALE, { dateStyle: "medium", timeZone: "UTC" });
const dateTimeFormat = new Intl.DateTimeFormat(LOCALE, { dateStyle: "medium", timeStyle: "short", timeZone: TIME_ZONE });

const EVENT_TITLES = { assigned: "Skill assigned", reassigned: "Skill reassigned", updated: "Skill updated" };

/** yyyy-mm-dd for a local date. */
function isoDate(d) {
  const pad = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

/** Parse yyyy-mm-dd as a UTC midnight timestamp (calendar maths without DST surprises). */
function utcDay(iso) {
  const [y, m, d] = iso.split("-").map(Number);
  return Date.UTC(y, m - 1, d);
}

/** Sort rank for skill priority: P-Escalated first, then P1, P2, P3… */
function priorityRank(value) {
  const v = (value || "").trim().toLowerCase();
  if (v === "p-escalated") return 0;
  const m = /^p(\d+)$/.exec(v);
  return m ? Number(m[1]) : 999;
}

function pct(part, whole) {
  return whole ? percentFormat.format(part / whole) : "–";
}

export default class CaseSkillDashboard extends LightningElement {
  @api cardTitle = "Case Skill History";
  @api fieldApiNames = DEFAULT_FIELDS;
  @api pageSize = 10;
  @api priorityFieldApiName = "Skill_Priority__c";

  rangeOptions = RANGE_OPTIONS;
  changeOptions = CHANGE_OPTIONS;

  options;
  data;
  errorMessage;
  isLoading = false;
  filters = this.defaultFilters();
  sortedBy = "changeCount";
  sortDirection = "desc";
  pageNumber = 1;
  openDropdown = null;
  details; // the case shown in the "View details" pop-up
  detailsLoading = false;
  detailsError;
  detailsCaseNumber;
  _timer;
  _requestId = 0;

  // ------------------------------------------------------------------ data

  /** Configured fields, plus the skill priority field even when a page's saved list leaves it out. */
  get fieldList() {
    const fields = (this.fieldApiNames || DEFAULT_FIELDS)
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    const priority = (this.priorityFieldApiName || "").trim();
    if (priority && !fields.some((f) => f.toLowerCase() === priority.toLowerCase())) {
      fields.push(priority);
    }
    return fields;
  }

  @wire(getFilterOptions, { fieldApiNames: "$fieldList" })
  wiredOptions({ data, error }) {
    if (data) {
      this.options = data;
    } else if (error) {
      this.errorMessage = this.reduceError(error);
    }
  }

  connectedCallback() {
    // Any click that isn't inside a filter dropdown closes the open dropdown.
    this._closeDropdowns = () => {
      this.openDropdown = null;
    };
    document.addEventListener("click", this._closeDropdowns);
    this.load();
  }

  disconnectedCallback() {
    document.removeEventListener("click", this._closeDropdowns);
  }

  defaultFilters() {
    const to = new Date();
    const from = new Date(to.getTime() - 30 * DAY_MS);
    return {
      range: "30",
      fromDate: isoDate(from),
      toDate: isoDate(to),
      recordTypeIds: [],
      changeFilter: "any",
      changedField: "",
      currentValues: {},
      search: ""
    };
  }

  async load() {
    const requestId = ++this._requestId;
    this.isLoading = true;
    try {
      const { range, ...payload } = this.filters; // eslint-disable-line no-unused-vars
      const result = await getDashboard({
        filtersJson: JSON.stringify(payload),
        fieldApiNames: this.fieldList
      });
      if (requestId !== this._requestId) return; // a newer request superseded this one
      this.data = result;
      this.pageNumber = 1;
      this.errorMessage = undefined;
    } catch (e) {
      if (requestId === this._requestId) this.errorMessage = this.reduceError(e);
    } finally {
      if (requestId === this._requestId) this.isLoading = false;
    }
  }

  scheduleLoad(delay = 250) {
    clearTimeout(this._timer);
    // eslint-disable-next-line @lwc/lwc/no-async-operation
    this._timer = setTimeout(() => this.load(), delay);
  }

  setFilter(patch, delay) {
    this.filters = { ...this.filters, ...patch };
    this.scheduleLoad(delay);
  }

  reduceError(error) {
    if (Array.isArray(error?.body)) return error.body.map((e) => e.message).join(", ");
    return error?.body?.message || error?.message || "Something went wrong loading the dashboard.";
  }

  // ------------------------------------------------------------------ filter handlers

  handleRange(event) {
    const range = event.detail.value;
    if (range === "custom") {
      this.filters = { ...this.filters, range };
      return;
    }
    const to = new Date();
    const from = new Date(to.getTime() - Number(range) * DAY_MS);
    this.setFilter({ range, fromDate: isoDate(from), toDate: isoDate(to) });
  }

  handleDate(event) {
    const name = event.target.dataset.name;
    if (!event.target.value) return;
    this.setFilter({ [name]: event.target.value, range: "custom" });
  }

  // ---- multi-select dropdowns (record type and current skill values)
  // Keys: "rt" = record type, "cv:<FieldApiName>" = current value of a skill field.

  selectedFor(key) {
    if (key === "rt") return this.filters.recordTypeIds;
    return this.filters.currentValues[key.slice(3)] || [];
  }

  setSelected(key, values) {
    if (key === "rt") {
      this.setFilter({ recordTypeIds: values });
    } else {
      this.setFilter({ currentValues: { ...this.filters.currentValues, [key.slice(3)]: values } });
    }
  }

  /** Clicks inside a dropdown must not reach the document listener that closes it. */
  keepDropdownOpen(event) {
    event.stopPropagation();
  }

  toggleDropdown(event) {
    const key = event.currentTarget.dataset.key;
    this.openDropdown = this.openDropdown === key ? null : key;
  }

  handleDropdownKeydown(event) {
    if (event.key === "Escape") this.openDropdown = null;
  }

  handleDropdownCheck(event) {
    const { key, value } = event.target.dataset;
    const current = this.selectedFor(key);
    const next = event.target.checked ? [...current, value] : current.filter((v) => v !== value);
    this.setSelected(key, next);
  }

  clearDropdown(event) {
    this.setSelected(event.currentTarget.dataset.key, []);
  }

  handleCombo(event) {
    this.setFilter({ [event.target.dataset.name]: event.detail.value });
  }

  handleSearch(event) {
    this.setFilter({ search: event.target.value }, 450);
  }

  handleReset() {
    this.filters = this.defaultFilters();
    this.scheduleLoad(0);
  }

  handleRefresh() {
    this.load();
  }

  // ------------------------------------------------------------------ filter view model

  get recordTypeOptions() {
    return this.options?.recordTypes || [];
  }
  get hasRecordTypes() {
    return this.recordTypeOptions.length > 0;
  }

  get isCustomRange() {
    return this.filters.range === "custom";
  }
  isPriorityField(apiName) {
    return (apiName || "").toLowerCase() === (this.priorityFieldApiName || "").toLowerCase();
  }

  /**
   * The multi-select filters in display order: current skill priority, record type, then the
   * other skill fields (Skill Region).
   */
  get dropdowns() {
    const fields = this.options?.fields || [];
    const specs = [];
    const priority = fields.find((f) => this.isPriorityField(f.apiName));
    if (priority) specs.push({ key: `cv:${priority.apiName}`, label: `Current ${priority.label}`, options: priority.values });
    if (this.hasRecordTypes) specs.push({ key: "rt", label: "Record type", options: this.recordTypeOptions });
    fields
      .filter((f) => !this.isPriorityField(f.apiName))
      .forEach((f) => specs.push({ key: `cv:${f.apiName}`, label: f.label, options: f.values }));

    return specs.map((spec) => {
      const selected = this.selectedFor(spec.key);
      const options = spec.options || [];
      const isOpen = this.openDropdown === spec.key;
      const labels = options.filter((o) => selected.includes(o.value)).map((o) => o.label);
      const summary = !selected.length ? "All" : labels.length <= 2 ? labels.join(", ") : `${labels.length} selected`;
      return {
        key: spec.key,
        label: spec.label,
        summary,
        buttonLabel: `${spec.label}: ${summary}`,
        isOpen,
        expanded: String(isOpen),
        hasSelection: selected.length > 0,
        isEmpty: options.length === 0,
        buttonClass: `ms-trigger${selected.length ? " ms-trigger_active" : ""}`,
        dropdownClass: `slds-dropdown-trigger slds-dropdown-trigger_click${isOpen ? " slds-is-open" : ""}`,
        items: options.map((o) => ({ ...o, checked: selected.includes(o.value) }))
      };
    });
  }
  get changedFieldOptions() {
    return [{ label: "Any skill field", value: "" }].concat(
      (this.options?.fields || []).map((f) => ({ label: f.label, value: f.apiName }))
    );
  }
  get activeFilterCount() {
    const f = this.filters;
    let n = f.recordTypeIds.length;
    n += Object.values(f.currentValues).reduce((sum, v) => sum + (v?.length || 0), 0);
    if (f.changeFilter !== "any") n++;
    if (f.changedField) n++;
    if (f.search) n++;
    return n;
  }
  get resetLabel() {
    return this.activeFilterCount ? `Reset filters (${this.activeFilterCount})` : "Reset filters";
  }

  // ------------------------------------------------------------------ KPIs

  get hasData() {
    return !!this.data;
  }
  get isEmpty() {
    return this.data && this.data.rows.length === 0;
  }
  get historyOff() {
    return this.data && !this.data.historyTracked;
  }
  get rangeLabel() {
    if (!this.data) return "";
    const from = longDayFormat.format(new Date(utcDay(this.data.fromDate)));
    const to = longDayFormat.format(new Date(utcDay(this.data.toDate)));
    return `Open cases · skill activity ${from} – ${to}`;
  }

  get kpis() {
    const d = this.data;
    if (!d) return [];
    const changedCases = d.casesChanged;
    const avg = changedCases ? (d.totalChanges / changedCases).toFixed(1) : "–";
    return [
      {
        key: "cases",
        label: "Open cases with skill records",
        value: numberFormat.format(d.casesWithSkills),
        note: "match the filters"
      },
      {
        key: "changed",
        label: "Cases with a skill change",
        value: numberFormat.format(changedCases),
        note: `${pct(changedCases, d.casesWithSkills)} of cases`
      },
      {
        key: "multiple",
        label: "Multiple changes (2+)",
        value: numberFormat.format(d.casesMultipleChanges),
        note: `${pct(d.casesMultipleChanges, d.casesWithSkills)} of cases`
      },
      {
        key: "total",
        label: "Total skill changes",
        value: numberFormat.format(d.totalChanges),
        note: `${avg} per changed case`
      }
    ];
  }

  get fieldBreakdown() {
    return (this.data?.changesByField || []).map((b) => ({
      key: b.label,
      text: `${b.label}: ${numberFormat.format(b.count)}`
    }));
  }

  // ------------------------------------------------------------------ table

  get columns() {
    const cols = [
      {
        label: "Case",
        fieldName: "caseUrl",
        type: "url",
        sortable: true,
        initialWidth: 110,
        typeAttributes: { label: { fieldName: "caseNumber" }, target: "_self" }
      },
      { label: "Subject", fieldName: "subject", sortable: true, wrapText: false }
    ];
    if (this.hasRecordTypes) {
      cols.push({ label: "Record Type", fieldName: "recordTypeName", sortable: true });
    }
    cols.push(
      { label: "Owner", fieldName: "ownerName", sortable: true }
    );
    const priorityIndex = this.priorityIndex;
    (this.data?.fieldLabels || []).forEach((label, i) => {
      const col = { label, fieldName: `cur${i}`, sortable: true };
      if (i === priorityIndex) col.initialWidth = 130;
      cols.push(col);
      cols.push({ label: `${label} history`, fieldName: `path${i}`, sortable: false, wrapText: true, initialWidth: 240 });
    });
    cols.push(
      { label: "Skill records", fieldName: "skillRecordCount", type: "number", sortable: true, initialWidth: 110 },
      {
        label: "Changes",
        fieldName: "changeCount",
        type: "number",
        sortable: true,
        initialWidth: 100,
        cellAttributes: { class: { fieldName: "changeClass" } }
      },
      {
        label: "Last change",
        fieldName: "lastChangeDate",
        type: "date",
        sortable: true,
        initialWidth: 170,
        typeAttributes: { year: "numeric", month: "short", day: "2-digit", hour: "2-digit", minute: "2-digit" }
      },
      {
        type: "button",
        initialWidth: 120,
        typeAttributes: { label: "View details", name: "details", variant: "base", title: "View this case's skill history" }
      }
    );
    return cols;
  }

  /** Index of the skill priority field among the dashboard's fields, or -1. */
  get priorityIndex() {
    const api = (this.priorityFieldApiName || "").toLowerCase();
    return (this.data?.fieldApiNames || []).findIndex((n) => n.toLowerCase() === api);
  }

  get sortedRows() {
    const priorityIndex = this.priorityIndex;
    const rows = (this.data?.rows || []).map((r) => {
      const row = {
        ...r,
        caseUrl: `/lightning/r/Case/${r.caseId}/view`,
        changeClass: r.changeCount > 1 ? "slds-text-color_error slds-text-title_bold" : ""
      };
      r.currentValues.forEach((v, i) => {
        row[`cur${i}`] = v;
        if (i === priorityIndex) row[`cur${i}Rank`] = priorityRank(v);
      });
      r.paths.forEach((v, i) => {
        row[`path${i}`] = v;
      });
      return row;
    });
    let field = this.sortedBy === "caseUrl" ? "caseNumber" : this.sortedBy;
    if (field === `cur${priorityIndex}`) field = `cur${priorityIndex}Rank`; // P-Escalated, P1, P2, P3…
    const dir = this.sortDirection === "asc" ? 1 : -1;
    return rows.sort((a, b) => {
      const x = a[field];
      const y = b[field];
      if (x == null && y == null) return 0;
      if (x == null) return 1;
      if (y == null) return -1;
      return (x > y ? 1 : x < y ? -1 : 0) * dir;
    });
  }

  // ------------------------------------------------------------------ pagination

  get pageSizeValue() {
    const n = parseInt(this.pageSize, 10);
    return n > 0 ? n : 10;
  }

  get totalRows() {
    return this.data?.rows.length || 0;
  }

  get totalPages() {
    return Math.max(1, Math.ceil(this.totalRows / this.pageSizeValue));
  }

  get tableRows() {
    const start = (this.pageNumber - 1) * this.pageSizeValue;
    return this.sortedRows.slice(start, start + this.pageSizeValue);
  }

  get rowCountLabel() {
    const n = this.totalRows;
    return `${numberFormat.format(n)} open case${n === 1 ? "" : "s"}`;
  }

  get pageRangeLabel() {
    if (!this.totalRows) return "";
    const start = (this.pageNumber - 1) * this.pageSizeValue + 1;
    const end = Math.min(this.totalRows, start + this.pageSizeValue - 1);
    return `Showing ${numberFormat.format(start)}–${numberFormat.format(end)} of ${numberFormat.format(this.totalRows)}`;
  }

  get showPagination() {
    return this.totalPages > 1;
  }

  get isFirstPage() {
    return this.pageNumber <= 1;
  }

  get isLastPage() {
    return this.pageNumber >= this.totalPages;
  }

  /** Up to 7 page buttons: first, last, and the pages around the current one, with gaps. */
  get pageButtons() {
    const total = this.totalPages;
    const current = this.pageNumber;
    const pages = new Set([1, total, current - 1, current, current + 1]);
    if (current <= 3) [2, 3, 4].forEach((p) => pages.add(p));
    if (current >= total - 2) [total - 1, total - 2, total - 3].forEach((p) => pages.add(p));
    const sorted = [...pages].filter((p) => p >= 1 && p <= total).sort((a, b) => a - b);
    const buttons = [];
    sorted.forEach((p, i) => {
      if (i > 0 && p - sorted[i - 1] > 1) {
        buttons.push({ key: `gap-${p}`, isGap: true });
      }
      const active = p === current;
      buttons.push({
        key: `p-${p}`,
        page: p,
        label: String(p),
        className: `page-btn${active ? " page-btn_active" : ""}`,
        ariaCurrent: active ? "page" : null,
        ariaLabel: `Page ${p}`
      });
    });
    return buttons;
  }

  goToPage(event) {
    this.pageNumber = Number(event.currentTarget.dataset.page);
  }

  previousPage() {
    if (!this.isFirstPage) this.pageNumber -= 1;
  }

  nextPage() {
    if (!this.isLastPage) this.pageNumber += 1;
  }

  // ------------------------------------------------------------------ "View details" pop-up

  async handleRowAction(event) {
    const { action, row } = event.detail;
    if (action.name !== "details") return;
    this.detailsCaseNumber = row.caseNumber;
    this.details = undefined;
    this.detailsError = undefined;
    this.detailsLoading = true;
    try {
      this.details = await getCaseHistory({ caseId: row.caseId, fieldApiNames: this.fieldList });
    } catch (e) {
      this.detailsError = this.reduceError(e);
    } finally {
      this.detailsLoading = false;
    }
  }

  get isDetailsOpen() {
    return !!this.detailsCaseNumber;
  }

  get detailsTitle() {
    return `Skill history · Case ${this.detailsCaseNumber}`;
  }

  get detailsSummary() {
    const d = this.details;
    if (!d) return "";
    const records = `${d.skillRecordCount} skill record${d.skillRecordCount === 1 ? "" : "s"}`;
    const changes = `${d.totalChanges} change${d.totalChanges === 1 ? "" : "s"}`;
    return d.subject ? `${d.subject} · ${records} · ${changes}` : `${records} · ${changes}`;
  }

  get detailsFields() {
    return (this.details?.fields || []).map((f) => ({
      key: f.label,
      label: f.label,
      value: f.currentValue ?? "Not set",
      since: f.currentSince ? `Since ${dateTimeFormat.format(new Date(f.currentSince))}` : "",
      changes: `${f.changeCount} change${f.changeCount === 1 ? "" : "s"}`
    }));
  }

  get detailsEvents() {
    return (this.details?.events || []).map((e, i) => {
      const changed = e.changes.filter((c) => c.changed);
      let title = EVENT_TITLES[e.kind] || "Skill changed";
      if (e.kind === "updated" && changed.length === 1) title = `${changed[0].label} changed`;
      return {
        key: `${e.kind}-${i}`,
        title,
        when: e.changedDate ? dateTimeFormat.format(new Date(e.changedDate)) : "",
        who: e.userName || "Unknown user",
        recordUrl: e.skillRecordId ? `/lightning/r/Case_Skill__c/${e.skillRecordId}/view` : null,
        changes: e.changes
          .filter((c) => c.changed || e.kind !== "updated")
          .map((c) => ({
            key: c.label,
            label: c.label,
            showOld: e.kind !== "assigned" && c.changed,
            oldValue: c.oldValue ?? "Blank",
            newValue: c.newValue ?? "Blank",
            unchanged: !c.changed && e.kind !== "assigned",
            rowClass: c.changed || e.kind === "assigned" ? "d-change" : "d-change d-change_unchanged"
          }))
      };
    });
  }

  get hasDetailsEvents() {
    return this.detailsEvents.length > 0;
  }

  get detailsHistoryOff() {
    return this.details && !this.details.historyTracked;
  }

  closeDetails() {
    this.detailsCaseNumber = undefined;
    this.details = undefined;
    this.detailsError = undefined;
  }

  handleDetailsKeydown(event) {
    if (event.key === "Escape") this.closeDetails();
  }

  handleSort(event) {
    this.sortedBy = event.detail.fieldName;
    this.sortDirection = event.detail.sortDirection;
    this.pageNumber = 1;
  }
}
