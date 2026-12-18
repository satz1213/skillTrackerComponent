/**
 * Skill-history logic shared by the Case Skill dashboard (CaseSkillDashboardController).
 *
 * A case's skill history is built from its Case_Skill__c records (matched by
 * Tracking_Case_Id__c, a text field holding the 15- or 18-character Case Id) and, when field
 * history tracking is on for Case_Skill__c, from Case_Skill__History:
 *   - the first record is the skill "assigned" to the case;
 *   - each later record is a "reassigned" skill, compared with the values before it;
 *   - each tracked edit to a record is an "updated" skill.
 * The newest record holds the case's current values.
 *
 * Fields are passed in by API name (by default Skill_Practice__c, Skill_Region__c and
 * Skill_Priority__c) and only
 * read through dynamic SOQL, so this class compiles in any org that has Case_Skill__c.
 */
public with sharing class CaseSkillHistoryController {
    public static final String SKILL_OBJECT = 'Case_Skill__c';
    public static final String HISTORY_OBJECT = 'Case_Skill__History';
    public static final String TRACKING_FIELD = 'Tracking_Case_Id__c';
    private static final Integer MAX_FIELDS = 10;

    // ---------------------------------------------------------------- fields

    /** The given Case_Skill__c fields that exist and the user can read, in order, without duplicates. */
    public static List<Schema.DescribeFieldResult> resolveFields(
        List<String> fieldApiNames
    ) {
        List<Schema.DescribeFieldResult> result = new List<Schema.DescribeFieldResult>();
        if (fieldApiNames == null) {
            return result;
        }
        Map<String, Schema.SObjectField> skillFields = Schema.SObjectType.Case_Skill__c.fields.getMap();
        Set<String> seen = new Set<String>();
        for (String raw : fieldApiNames) {
            String key = raw == null ? '' : raw.trim().toLowerCase();
            if (
                String.isBlank(key) ||
                seen.contains(key) ||
                !skillFields.containsKey(key)
            ) {
                continue;
            }
            Schema.DescribeFieldResult dfr = skillFields.get(key).getDescribe();
            if (!dfr.isAccessible()) {
                continue;
            }
            seen.add(key);
            result.add(dfr);
            if (result.size() == MAX_FIELDS) {
                break;
            }
        }
        return result;
    }

    /** Fields to select on Case_Skill__c for build(): system fields, tracking Id and the given fields. */
    public static Set<String> selectFields(
        List<Schema.DescribeFieldResult> fields
    ) {
        Set<String> selectList = new Set<String>{
            'Id',
            'Name',
            'CreatedDate',
            'CreatedById',
            'CreatedBy.Name',
            TRACKING_FIELD
        };
        for (Schema.DescribeFieldResult dfr : fields) {
            selectList.add(dfr.getName());
            String namePath = nameFieldPath(dfr);
            if (namePath != null) {
                selectList.add(namePath);
            }
        }
        return selectList;
    }

    /** For a lookup, the path to the related record's Name, so a name shows instead of an Id. */
    private static String nameFieldPath(Schema.DescribeFieldResult dfr) {
        if (
            dfr.getType() != Schema.DisplayType.REFERENCE ||
            dfr.getRelationshipName() == null
        ) {
            return null;
        }
        List<Schema.SObjectType> targets = dfr.getReferenceTo();
        if (
            targets.size() == 1 &&
            !targets[0].getDescribe().fields.getMap().containsKey('name')
        ) {
            return null;
        }
        return dfr.getRelationshipName() + '.Name';
    }

    /** Tracking_Case_Id__c may hold the 15- or the 18-character Case Id. */
    public static Set<String> trackingIds(Id caseId) {
        String full = String.valueOf(caseId);
        return new Set<String>{ full, full.left(15) };
    }

    /** The Case Id in a Tracking_Case_Id__c value, or null when it isn't one. */
    public static Id toCaseId(String value) {
        if (String.isBlank(value)) {
            return null;
        }
        String v = value.trim();
        if (v.length() != 15 && v.length() != 18) {
            return null;
        }
        try {
            Id parsed = Id.valueOf(v);
            return parsed.getSobjectType() == Case.SObjectType ? parsed : null;
        } catch (Exception e) {
            return null;
        }
    }

    // ---------------------------------------------------------------- history

    /** True when field history tracking is on for Case_Skill__c (the history object exists). */
    public static Boolean isHistoryTracked() {
        try {
            return !Schema.describeSObjects(new List<String>{ HISTORY_OBJECT })
                .isEmpty();
        } catch (Exception e) {
            return false;
        }
    }

    /**
     * History rows for the given Case_Skill__c records, oldest first. Dynamic SOQL, because
     * Case_Skill__History only exists once history tracking is on.
     */
    public static List<HistoryRow> queryHistory(
        Set<Id> parentIds,
        List<Schema.DescribeFieldResult> fields,
        Integer maxRows
    ) {
        List<String> names = new List<String>();
        for (Schema.DescribeFieldResult dfr : fields) {
            names.add(dfr.getName());
        }
        String soql =
            'SELECT Id, ParentId, Field, OldValue, NewValue, CreatedDate, CreatedById, CreatedBy.Name' +
            ' FROM ' +
            HISTORY_OBJECT +
            ' WHERE ParentId IN :parentIds AND Field IN :names' +
            ' ORDER BY CreatedDate DESC, Id DESC LIMIT ' +
            maxRows;
        List<SObject> records = Database.queryWithBinds(
            soql,
            new Map<String, Object>{
                'parentIds' => parentIds,
                'names' => names
            },
            AccessLevel.USER_MODE
        );
        // Newest first so the limit keeps the latest rows; return oldest first.
        List<HistoryRow> rows = new List<HistoryRow>();
        for (Integer i = records.size() - 1; i >= 0; i--) {
            SObject h = records[i];
            SObject createdBy = h.getSObject('CreatedBy');
            rows.add(
                new HistoryRow(
                    (Id) h.get('ParentId'),
                    (String) h.get('Field'),
                    h.get('OldValue'),
                    h.get('NewValue'),
                    (Datetime) h.get('CreatedDate'),
                    (Id) h.get('CreatedById'),
                    createdBy == null ? null : (String) createdBy.get('Name')
                )
            );
        }
        return rows;
    }

    // ---------------------------------------------------------------- shaping

    /** One case's skill history. records and rows must both be oldest first. */
    public static SkillHistory build(
        List<Schema.DescribeFieldResult> fields,
        List<SObject> records,
        List<HistoryRow> rows
    ) {
        SkillHistory result = new SkillHistory();
        result.skillRecordCount = records.size();

        Map<String, Schema.DescribeFieldResult> describeByKey = new Map<String, Schema.DescribeFieldResult>();
        Map<String, FieldInfo> infoByKey = new Map<String, FieldInfo>();
        SObject latest = records.isEmpty() ? null : records[records.size() - 1];
        for (Schema.DescribeFieldResult dfr : fields) {
            String key = dfr.getName().toLowerCase();
            describeByKey.put(key, dfr);
            FieldInfo info = new FieldInfo();
            info.apiName = dfr.getName();
            info.label = dfr.getLabel();
            info.currentValue = latest == null
                ? null
                : currentValue(latest, dfr);
            info.changeCount = 0;
            infoByKey.put(key, info);
            result.fields.add(info);
        }

        // A record's starting values: the oldest tracked "old value", else its current value.
        Map<Id, Map<String, String>> initialByRecord = new Map<Id, Map<String, String>>();
        for (HistoryRow row : rows) {
            Schema.DescribeFieldResult dfr = describeByKey.get(
                row.field == null ? '' : row.field.toLowerCase()
            );
            if (dfr == null || isLookupIdRow(row, dfr)) {
                continue;
            }
            if (!initialByRecord.containsKey(row.parentId)) {
                initialByRecord.put(row.parentId, new Map<String, String>());
            }
            Map<String, String> initial = initialByRecord.get(row.parentId);
            String key = dfr.getName().toLowerCase();
            if (!initial.containsKey(key)) {
                initial.put(key, formatValue(row.oldValue, dfr));
            }
        }

        // Merge record creations and history edits into one chronological list of steps.
        List<Step> steps = new List<Step>();
        Integer seq = 0;
        for (SObject rec : records) {
            steps.add(
                new Step((Datetime) rec.get('CreatedDate'), 0, seq++, rec, null)
            );
        }
        List<HistoryRow> grouped;
        String groupKey;
        for (HistoryRow row : rows) {
            String key =
                row.parentId +
                ':' +
                row.createdDate?.getTime() +
                ':' +
                row.userId;
            if (key != groupKey) {
                grouped = new List<HistoryRow>();
                steps.add(new Step(row.createdDate, 1, seq++, null, grouped));
                groupKey = key;
            }
            grouped.add(row);
        }
        steps.sort();

        // state = each field's last real (non-blank) value for the case. A blank value means
        // "not set yet", not a skill change, so it never replaces a real value.
        Map<String, String> state = new Map<String, String>();
        Boolean first = true;
        ChangeEvent assignedEvent;
        for (Step step : steps) {
            if (step.record != null) {
                SObject rec = step.record;
                SObject createdBy = rec.getSObject('CreatedBy');
                ChangeEvent event = new ChangeEvent(
                    first ? 'assigned' : 'reassigned',
                    rec.Id,
                    step.at,
                    createdBy == null ? null : (String) createdBy.get('Name')
                );
                Map<String, String> initial = initialByRecord.containsKey(
                        rec.Id
                    )
                    ? initialByRecord.get(rec.Id)
                    : new Map<String, String>();
                for (Schema.DescribeFieldResult dfr : fields) {
                    String key = dfr.getName().toLowerCase();
                    String newValue = initial.containsKey(key)
                        ? initial.get(key)
                        : currentValue(rec, dfr);
                    String oldValue = state.get(key);
                    if (newValue == null) {
                        newValue = oldValue; // created blank: keeps the previous value
                    }
                    Boolean changed = first
                        ? newValue != null
                        : oldValue != newValue;
                    event.changes.add(
                        new FieldChange(
                            dfr.getName(),
                            first ? null : oldValue,
                            newValue,
                            changed
                        )
                    );
                    FieldInfo info = infoByKey.get(key);
                    if (first || changed) {
                        info.currentSince = step.at;
                    }
                    if (!first && changed) {
                        countChange(result, info, event.userName);
                    }
                    state.put(key, newValue);
                }
                result.events.add(event);
                if (first) {
                    assignedEvent = event;
                }
                first = false;
            } else {
                HistoryRow head = step.rows[0];
                ChangeEvent event = new ChangeEvent(
                    'updated',
                    head.parentId,
                    step.at,
                    head.userName
                );
                for (HistoryRow row : step.rows) {
                    String key = row.field == null
                        ? ''
                        : row.field.toLowerCase();
                    Schema.DescribeFieldResult dfr = describeByKey.get(key);
                    if (dfr == null || isLookupIdRow(row, dfr)) {
                        continue;
                    }
                    String newValue = formatValue(row.newValue, dfr);
                    String oldValue = state.get(key);
                    if (newValue == null || newValue == oldValue) {
                        continue; // cleared, or set to the value it already had: not a change
                    }
                    FieldInfo info = infoByKey.get(key);
                    info.currentSince = step.at;
                    state.put(key, newValue);
                    if (oldValue == null) {
                        // The field's first value, filled in after the record was created
                        // blank: part of the initial assignment, not a change.
                        fillAssignment(assignedEvent, dfr.getName(), newValue);
                        continue;
                    }
                    event.changes.add(
                        new FieldChange(dfr.getName(), oldValue, newValue, true)
                    );
                    countChange(result, info, row.userName);
                }
                if (!event.changes.isEmpty()) {
                    result.events.add(event);
                }
            }
        }
        // The newest record may still be blank: show the last real value instead.
        for (FieldInfo info : result.fields) {
            if (info.currentValue == null) {
                info.currentValue = state.get(info.apiName.toLowerCase());
            }
        }
        return result;
    }

    /** Puts a field's first value into the "assigned" event when it was filled in after creation. */
    private static void fillAssignment(
        ChangeEvent assigned,
        String fieldApiName,
        String value
    ) {
        if (assigned == null) {
            return;
        }
        for (FieldChange fc : assigned.changes) {
            if (fc.fieldApiName == fieldApiName && fc.newValue == null) {
                fc.newValue = value;
                fc.changed = true;
            }
        }
    }

    private static void countChange(
        SkillHistory result,
        FieldInfo info,
        String userName
    ) {
        info.changeCount++;
        info.lastChangedByName = userName;
        result.totalChanges++;
    }

    /** A lookup change writes two history rows: one with Ids, one with names. Keep the names. */
    private static Boolean isLookupIdRow(
        HistoryRow row,
        Schema.DescribeFieldResult dfr
    ) {
        if (dfr.getType() != Schema.DisplayType.REFERENCE) {
            return false;
        }
        Object sample = row.newValue != null ? row.newValue : row.oldValue;
        if (sample == null) {
            return false;
        }
        String value = String.valueOf(sample);
        if (value.length() != 15 && value.length() != 18) {
            return false;
        }
        try {
            return Id.valueOf(value).getSobjectType() != null;
        } catch (Exception e) {
            return false;
        }
    }

    private static String currentValue(
        SObject record,
        Schema.DescribeFieldResult dfr
    ) {
        String namePath = nameFieldPath(dfr);
        if (namePath != null) {
            SObject related = record.getSObject(dfr.getRelationshipName());
            if (related != null) {
                return String.valueOf(related.get('Name'));
            }
        }
        return formatValue(record.get(dfr.getName()), dfr);
    }

    private static Map<String, Map<String, String>> picklistLabelCache = new Map<String, Map<String, String>>();

    /** Display text for a field value: picklist labels, formatted dates, Yes/No. */
    @TestVisible
    private static String formatValue(
        Object raw,
        Schema.DescribeFieldResult dfr
    ) {
        if (
            raw == null ||
            (raw instanceof String && String.isBlank((String) raw))
        ) {
            return null;
        }
        Schema.DisplayType type = dfr.getType();
        if (
            type == Schema.DisplayType.PICKLIST ||
            type == Schema.DisplayType.MULTIPICKLIST
        ) {
            Map<String, String> labels = picklistLabels(dfr);
            List<String> out = new List<String>();
            for (String part : String.valueOf(raw).split(';')) {
                out.add(labels.containsKey(part) ? labels.get(part) : part);
            }
            return String.join(out, ', ');
        }
        if (raw instanceof Date) {
            return ((Date) raw).format();
        }
        if (raw instanceof Datetime) {
            return ((Datetime) raw).format();
        }
        if (raw instanceof Boolean) {
            return (Boolean) raw ? 'Yes' : 'No';
        }
        return String.valueOf(raw);
    }

    private static Map<String, String> picklistLabels(
        Schema.DescribeFieldResult dfr
    ) {
        String key = dfr.getName();
        if (!picklistLabelCache.containsKey(key)) {
            Map<String, String> labels = new Map<String, String>();
            for (Schema.PicklistEntry entry : dfr.getPicklistValues()) {
                labels.put(entry.getValue(), entry.getLabel());
            }
            picklistLabelCache.put(key, labels);
        }
        return picklistLabelCache.get(key);
    }

    // ---------------------------------------------------------------- types

    /** One timeline step: a record creation (record set) or one save's history rows. */
    private class Step implements Comparable {
        Datetime at;
        Integer kindOrder;
        Integer seq;
        SObject record;
        List<HistoryRow> rows;

        Step(
            Datetime at,
            Integer kindOrder,
            Integer seq,
            SObject record,
            List<HistoryRow> rows
        ) {
            this.at = at;
            this.kindOrder = kindOrder;
            this.seq = seq;
            this.record = record;
            this.rows = rows;
        }

        public Integer compareTo(Object other) {
            Step that = (Step) other;
            Long a = at == null ? 0 : at.getTime();
            Long b = that.at == null ? 0 : that.at.getTime();
            if (a != b) {
                return a < b ? -1 : 1;
            }
            if (kindOrder != that.kindOrder) {
                return kindOrder - that.kindOrder;
            }
            return seq - that.seq;
        }
    }

    public class HistoryRow {
        public Id parentId;
        public String field;
        public Object oldValue;
        public Object newValue;
        public Datetime createdDate;
        public Id userId;
        public String userName;

        public HistoryRow(
            Id parentId,
            String field,
            Object oldValue,
            Object newValue,
            Datetime createdDate,
            Id userId,
            String userName
        ) {
            this.parentId = parentId;
            this.field = field;
            this.oldValue = oldValue;
            this.newValue = newValue;
            this.createdDate = createdDate;
            this.userId = userId;
            this.userName = userName;
        }
    }

    public class SkillHistory {
        public Integer skillRecordCount = 0;
        /** Changes after the first assignment. */
        public Integer totalChanges = 0;
        /** Parallel to the fields passed to build(). */
        public List<FieldInfo> fields = new List<FieldInfo>();
        /** Oldest first. */
        public List<ChangeEvent> events = new List<ChangeEvent>();
    }

    public class FieldInfo {
        public String apiName;
        public String label;
        public String currentValue;
        public Datetime currentSince;
        public String lastChangedByName;
        public Integer changeCount;
    }

    public class ChangeEvent {
        /** assigned (first Case Skill record), reassigned (a later record) or updated (an edit). */
        public String kind;
        public Id skillRecordId;
        public Datetime changedDate;
        public String userName;
        public List<FieldChange> changes = new List<FieldChange>();

        public ChangeEvent(
            String kind,
            Id skillRecordId,
            Datetime changedDate,
            String userName
        ) {
            this.kind = kind;
            this.skillRecordId = skillRecordId;
            this.changedDate = changedDate;
            this.userName = userName;
        }
    }

    public class FieldChange {
        public String fieldApiName;
        public String oldValue;
        public String newValue;
        /** False when a new skill record kept this field's value. */
        public Boolean changed;

        public FieldChange(
            String fieldApiName,
            String oldValue,
            String newValue,
            Boolean changed
        ) {
            this.fieldApiName = fieldApiName;
            this.oldValue = oldValue;
            this.newValue = newValue;
            this.changed = changed;
        }
    }
}
