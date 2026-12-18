import { LightningElement, api, wire } from "lwc";
import { getRecord } from "lightning/uiRecordApi";
import LOCALE from "@salesforce/i18n/locale";
import TIME_ZONE from "@salesforce/i18n/timeZone";
import getCaseHistory from "@salesforce/apex/CaseSkillDashboardController.getCaseHistory";

/** The Case Skill fields shown, the same as the dashboard. Fixed here, so no page setting can change them. */
const SKILL_FIELDS = ["Skill_Practice__c", "Skill_Region__c", "Skill_Priority__c"];

const dateTimeFormat = new Intl.DateTimeFormat(LOCALE, { dateStyle: "medium", timeStyle: "short", timeZone: TIME_ZONE });
const EVENT_TITLES = { assigned: "Skill assigned", reassigned: "Skill reassigned", updated: "Skill updated" };

/**
 * Case record page: the case's current skill (Skill Practice, Skill Region, Skill Priority) and,
 * when it has changed, an expandable history of every change, newest first.
 */
export default class CaseSkillHistory extends LightningElement {
  @api recordId;

  details;
  errorMessage;
  isLoading = false;
  isExpanded = false;
  _lastModified;

  // Reload when the case is saved: routing automation can create a new skill record on save.
  @wire(getRecord, { recordId: "$recordId", fields: ["Case.LastModifiedDate"] })
  wiredCase({ data, error }) {
    if (data) {
      const stamp = data.fields.LastModifiedDate.value;
      if (stamp !== this._lastModified) {
        this._lastModified = stamp;
        this.load();
      }
    } else if (error && !this.details) {
      this.load();
    }
  }

  async load() {
    if (!this.recordId) return;
    this.isLoading = true;
    try {
      this.details = await getCaseHistory({ caseId: this.recordId, fieldApiNames: SKILL_FIELDS });
      this.errorMessage = undefined;
    } catch (e) {
      this.errorMessage = e?.body?.message || e?.message || "The skill history could not be loaded.";
    } finally {
      this.isLoading = false;
    }
  }

  handleRefresh() {
    this.load();
  }

  toggleHistory() {
    this.isExpanded = !this.isExpanded;
  }

  // ------------------------------------------------------------------ view model

  get hasSkill() {
    return this.details && this.details.events.length > 0;
  }

  get noSkill() {
    return this.details && this.details.events.length === 0;
  }

  get currentFields() {
    return (this.details?.fields || []).map((f) => ({
      key: f.label,
      label: f.label,
      value: f.currentValue ?? "Not set",
      isEmpty: f.currentValue == null,
      valueClass: f.currentValue == null ? "value value_empty" : "value",
      since: f.currentSince ? `Since ${dateTimeFormat.format(new Date(f.currentSince))}` : ""
    }));
  }

  get changeCount() {
    return this.details?.totalChanges || 0;
  }

  get hasHistory() {
    return this.changeCount > 0;
  }

  get toggleLabel() {
    const n = this.changeCount;
    const what = `${n} change${n === 1 ? "" : "s"}`;
    return this.isExpanded ? `Hide history (${what})` : `Show history (${what})`;
  }

  get toggleIcon() {
    return this.isExpanded ? "utility:chevronup" : "utility:chevrondown";
  }

  get expandedAttr() {
    return String(this.isExpanded);
  }

  get historyOff() {
    return this.details && !this.details.historyTracked;
  }

  get events() {
    return (this.details?.events || []).map((e, i) => {
      const changed = e.changes.filter((c) => c.changed);
      let title = EVENT_TITLES[e.kind] || "Skill changed";
      if (e.kind === "updated" && changed.length === 1) title = `${changed[0].label} changed`;
      // An assignment lists every value; later entries list only what changed.
      const shown = e.kind === "assigned" ? e.changes.filter((c) => c.newValue != null) : changed;
      return {
        key: `${e.kind}-${i}`,
        title,
        when: e.changedDate ? dateTimeFormat.format(new Date(e.changedDate)) : "",
        who: e.userName || "Unknown user",
        dotClass: e.kind === "assigned" ? "dot dot_assigned" : "dot",
        changes: shown.map((c) => ({
          key: c.label,
          label: c.label,
          showOld: e.kind !== "assigned",
          oldValue: c.oldValue ?? "Blank",
          newValue: c.newValue ?? "Blank"
        }))
      };
    });
  }
}
