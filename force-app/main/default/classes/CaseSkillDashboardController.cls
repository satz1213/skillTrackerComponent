/**
 * Serves the caseSkillDashboard LWC: skill history across open cases, with filters.
 *
 * Which cases: open cases only (closed cases are never loaded) with skill activity (a
 * Case_Skill__c record created, or a tracked edit to one) between fromDate and toDate, narrowed by
 * record type and a case number / subject search. Each case's full skill history is rebuilt with
 * CaseSkillHistoryController.build, and the skill filters (how many changes, which field changed,
 * current values) are applied to it.
 *
 * Case_Skill__c links to Case through Tracking_Case_Id__c, a text field holding the 15- or
 * 18-character Case Id, so the join is done here in Apex rather than in a report. Every
 * Case_Skill__c field is read through dynamic SOQL by API name.
 */
public with sharing class CaseSkillDashboardController {
    @TestVisible
    private static Integer maxCases = 2000;
    private static final Integer MAX_SKILL_ROWS = 20000;
    private static final Integer MAX_HISTORY_ROWS = 20000;
    private static final Integer MAX_PATH_VALUES = 6;
    private static final String DEFAULT_FIELDS = 'Skill_Practice__c,Skill_Region__c,Skill_Priority__c';

    // ------------------------------------------------------------------ filter options

    @AuraEnabled(cacheable=true)
    public static FilterOptions getFilterOptions(List<String> fieldApiNames) {
        FilterOptions result = new FilterOptions();
        for (
            Schema.RecordTypeInfo info : Schema.SObjectType.Case.getRecordTypeInfos()
        ) {
            if (info.isActive() && info.isAvailable() && !info.isMaster()) {
                result.recordTypes.add(
                    new Option(info.getName(), info.getRecordTypeId())
                );
            }
        }
        for (
            Schema.DescribeFieldResult dfr : CaseSkillHistoryController.resolveFields(
                fieldList(fieldApiNames)
            )
        ) {
            FieldOptions field = new FieldOptions();
            field.apiName = dfr.getName();
            field.label = dfr.getLabel();
            field.values = picklistOptions(dfr);
            result.fields.add(field);
        }
        result.historyTracked = CaseSkillHistoryController.isHistoryTracked();
        return result;
    }

    /** Value = label, because the dashboard compares against display labels. */
    private static List<Option> picklistOptions(Schema.DescribeFieldResult dfr) {
        List<Option> options = new List<Option>();
        if (
            dfr.getType() != Schema.DisplayType.PICKLIST &&
            dfr.getType() != Schema.DisplayType.MULTIPICKLIST
        ) {
            return options;
        }
        for (Schema.PicklistEntry entry : dfr.getPicklistValues()) {
            if (entry.isActive()) {
                options.add(new Option(entry.getLabel(), entry.getLabel()));
            }
        }
        return options;
    }

    // ------------------------------------------------------------------ dashboard

    @AuraEnabled
    public static DashboardResult getDashboard(
        String filtersJson,
        List<String> fieldApiNames
    ) {
        Filters f = String.isBlank(filtersJson)
            ? new Filters()
            : (Filters) JSON.deserialize(filtersJson, Filters.class);
        f.normalize();

        List<Schema.DescribeFieldResult> fields = CaseSkillHistoryController.resolveFields(
            fieldList(fieldApiNames)
        );
        if (fields.isEmpty()) {
            throw handled(
                'None of the configured fields exist on Case Skill or are visible to you.'
            );
        }
        Boolean historyTracked = CaseSkillHistoryController.isHistoryTracked();
        Datetime fromDt = Datetime.newInstance(f.fromDate, Time.newInstance(0, 0, 0, 0));
        Datetime toDt = Datetime.newInstance(
            f.toDate.addDays(1),
            Time.newInstance(0, 0, 0, 0)
        );

        DashboardResult result = new DashboardResult();
        result.fromDate = f.fromDate;
        result.toDate = f.toDate;
        result.historyTracked = historyTracked;
        for (Schema.DescribeFieldResult dfr : fields) {
            result.fieldLabels.add(dfr.getLabel());
            result.fieldApiNames.add(dfr.getName());
            result.changesByField.add(new Bucket(dfr.getLabel(), 0));
        }

        Set<Id> candidates = activeCaseIds(fromDt, toDt, fields, historyTracked);
        if (candidates.isEmpty()) {
            return result;
        }
        List<Case> cases = queryCases(candidates, f);
        if (cases.size() > maxCases) {
            result.truncated = true;
            cases = sublist(cases, maxCases);
        }

        Map<Id, List<SObject>> skillsByCase = querySkillRecords(cases, fields);
        Map<Id, List<CaseSkillHistoryController.HistoryRow>> rowsByCase = new Map<Id, List<CaseSkillHistoryController.HistoryRow>>();
        if (historyTracked && !skillsByCase.isEmpty()) {
            Map<Id, Id> caseBySkill = new Map<Id, Id>();
            for (Id caseId : skillsByCase.keySet()) {
                for (SObject rec : skillsByCase.get(caseId)) {
                    caseBySkill.put(rec.Id, caseId);
                }
            }
            for (
                CaseSkillHistoryController.HistoryRow row : CaseSkillHistoryController.queryHistory(
                    caseBySkill.keySet(),
                    fields,
                    MAX_HISTORY_ROWS
                )
            ) {
                Id caseId = caseBySkill.get(row.parentId);
                if (!rowsByCase.containsKey(caseId)) {
                    rowsByCase.put(
                        caseId,
                        new List<CaseSkillHistoryController.HistoryRow>()
                    );
                }
                rowsByCase.get(caseId).add(row);
            }
        }

        Aggregator agg = new Aggregator(result, fields, f);
        for (Case c : cases) {
            List<SObject> skills = skillsByCase.get(c.Id);
            if (skills == null || skills.isEmpty()) {
                continue;
            }
            List<CaseSkillHistoryController.HistoryRow> rows = rowsByCase.containsKey(
                    c.Id
                )
                ? rowsByCase.get(c.Id)
                : new List<CaseSkillHistoryController.HistoryRow>();
            CaseSkillHistoryController.SkillHistory history = CaseSkillHistoryController.build(
                fields,
                skills,
                rows
            );
            if (agg.matches(history)) {
                agg.add(c, history);
            }
        }
        return result;
    }

    // ------------------------------------------------------------------ case details

    /** One case's full skill history, for the dashboard's "View details" pop-up. Newest event first. */
    @AuraEnabled
    public static CaseDetails getCaseHistory(Id caseId, List<String> fieldApiNames) {
        if (caseId == null || caseId.getSobjectType() != Case.SObjectType) {
            throw handled('A valid Case Id is required.');
        }
        List<Schema.DescribeFieldResult> fields = CaseSkillHistoryController.resolveFields(
            fieldList(fieldApiNames)
        );
        if (fields.isEmpty()) {
            throw handled(
                'None of the configured fields exist on Case Skill or are visible to you.'
            );
        }
        List<Case> cases = Database.queryWithBinds(
            'SELECT Id, CaseNumber, Subject FROM Case WHERE Id = :caseId LIMIT 1',
            new Map<String, Object>{ 'caseId' => caseId },
            AccessLevel.USER_MODE
        );
        if (cases.isEmpty()) {
            throw handled('The case was not found, or you cannot access it.');
        }
        Boolean historyTracked = CaseSkillHistoryController.isHistoryTracked();
        List<SObject> skills = querySkillRecords(cases, fields).get(caseId);
        skills = skills == null ? new List<SObject>() : skills;
        List<CaseSkillHistoryController.HistoryRow> rows = new List<CaseSkillHistoryController.HistoryRow>();
        if (historyTracked && !skills.isEmpty()) {
            rows = CaseSkillHistoryController.queryHistory(
                new Map<Id, SObject>(skills).keySet(),
                fields,
                MAX_HISTORY_ROWS
            );
        }
        CaseSkillHistoryController.SkillHistory h = CaseSkillHistoryController.build(
            fields,
            skills,
            rows
        );

        Map<String, String> labelByApi = new Map<String, String>();
        CaseDetails details = new CaseDetails();
        details.caseId = caseId;
        details.caseNumber = cases[0].CaseNumber;
        details.subject = cases[0].Subject;
        details.historyTracked = historyTracked;
        details.skillRecordCount = h.skillRecordCount;
        details.totalChanges = h.totalChanges;
        for (CaseSkillHistoryController.FieldInfo info : h.fields) {
            labelByApi.put(info.apiName, info.label);
            DetailField f = new DetailField();
            f.label = info.label;
            f.currentValue = info.currentValue;
            f.currentSince = info.currentSince;
            f.changeCount = info.changeCount;
            details.fields.add(f);
        }
        for (Integer i = h.events.size() - 1; i >= 0; i--) {
            CaseSkillHistoryController.ChangeEvent e = h.events[i];
            DetailEvent d = new DetailEvent();
            d.kind = e.kind;
            d.changedDate = e.changedDate;
            d.userName = e.userName;
            d.skillRecordId = e.skillRecordId;
            for (CaseSkillHistoryController.FieldChange c : e.changes) {
                DetailChange dc = new DetailChange();
                dc.label = labelByApi.get(c.fieldApiName);
                dc.oldValue = c.oldValue;
                dc.newValue = c.newValue;
                dc.changed = c.changed;
                d.changes.add(dc);
            }
            details.events.add(d);
        }
        return details;
    }

    // ------------------------------------------------------------------ queries

    /** Cases with a skill record created, or a tracked skill edit, in the date range. */
    private static Set<Id> activeCaseIds(
        Datetime fromDt,
        Datetime toDt,
        List<Schema.DescribeFieldResult> fields,
        Boolean historyTracked
    ) {
        Set<Id> ids = new Set<Id>();
        String tracking = CaseSkillHistoryController.TRACKING_FIELD;
        String skillSoql =
            'SELECT ' +
            tracking +
            ' FROM ' +
            CaseSkillHistoryController.SKILL_OBJECT +
            ' WHERE CreatedDate >= :fromDt AND CreatedDate < :toDt AND ' +
            tracking +
            ' != NULL LIMIT ' +
            MAX_SKILL_ROWS;
        for (
            SObject cs : Database.queryWithBinds(
                skillSoql,
                new Map<String, Object>{ 'fromDt' => fromDt, 'toDt' => toDt },
                AccessLevel.USER_MODE
            )
        ) {
            addCaseId(ids, (String) cs.get(tracking));
        }
        if (historyTracked) {
            List<String> names = new List<String>();
            for (Schema.DescribeFieldResult dfr : fields) {
                names.add(dfr.getName());
            }
            String soql =
                'SELECT Parent.' +
                tracking +
                ' FROM ' +
                CaseSkillHistoryController.HISTORY_OBJECT +
                ' WHERE CreatedDate >= :fromDt AND CreatedDate < :toDt AND Field IN :names' +
                ' LIMIT ' +
                MAX_HISTORY_ROWS;
            for (
                SObject h : Database.queryWithBinds(
                    soql,
                    new Map<String, Object>{
                        'fromDt' => fromDt,
                        'toDt' => toDt,
                        'names' => names
                    },
                    AccessLevel.USER_MODE
                )
            ) {
                SObject parent = h.getSObject('Parent');
                if (parent != null) {
                    addCaseId(ids, (String) parent.get(tracking));
                }
            }
        }
        return ids;
    }

    private static void addCaseId(Set<Id> ids, String value) {
        Id caseId = CaseSkillHistoryController.toCaseId(value);
        if (caseId != null) {
            ids.add(caseId);
        }
    }

    private static Boolean hasRecordTypes() {
        return Schema.SObjectType.Case.fields.getMap().containsKey('recordtypeid');
    }

    private static List<Case> queryCases(Set<Id> caseIds, Filters f) {
        Boolean recordTypes = hasRecordTypes();
        List<String> conditions = new List<String>{ 'Id IN :caseIds', 'IsClosed = false' };
        Map<String, Object> binds = new Map<String, Object>{
            'caseIds' => caseIds
        };
        if (recordTypes && !f.recordTypeIds.isEmpty()) {
            conditions.add('RecordTypeId IN :recordTypeIds');
            binds.put('recordTypeIds', f.recordTypeIds);
        }
        if (String.isNotBlank(f.search)) {
            conditions.add('(CaseNumber LIKE :search OR Subject LIKE :search)');
            binds.put('search', '%' + f.search.trim() + '%');
        }
        String soql =
            'SELECT Id, CaseNumber, Subject, CreatedDate, Owner.Name' +
            (recordTypes ? ', RecordType.Name' : '') +
            ' FROM Case WHERE ' +
            String.join(conditions, ' AND ') +
            ' ORDER BY CreatedDate DESC LIMIT ' +
            (maxCases + 1);
        return Database.queryWithBinds(soql, binds, AccessLevel.USER_MODE);
    }

    private static Map<Id, List<SObject>> querySkillRecords(
        List<Case> cases,
        List<Schema.DescribeFieldResult> fields
    ) {
        Set<String> trackingIds = new Set<String>();
        for (Case c : cases) {
            trackingIds.addAll(CaseSkillHistoryController.trackingIds(c.Id));
        }
        String tracking = CaseSkillHistoryController.TRACKING_FIELD;
        Set<String> selectList = CaseSkillHistoryController.selectFields(fields);
        String soql =
            'SELECT ' +
            String.join(new List<String>(selectList), ', ') +
            ' FROM ' +
            CaseSkillHistoryController.SKILL_OBJECT +
            ' WHERE ' +
            tracking +
            ' IN :trackingIds' +
            ' ORDER BY CreatedDate ASC, Id ASC LIMIT ' +
            MAX_SKILL_ROWS;
        Map<Id, List<SObject>> byCase = new Map<Id, List<SObject>>();
        for (
            SObject rec : Database.queryWithBinds(
                soql,
                new Map<String, Object>{ 'trackingIds' => trackingIds },
                AccessLevel.USER_MODE
            )
        ) {
            Id caseId = CaseSkillHistoryController.toCaseId(
                (String) rec.get(tracking)
            );
            if (caseId == null) {
                continue;
            }
            if (!byCase.containsKey(caseId)) {
                byCase.put(caseId, new List<SObject>());
            }
            byCase.get(caseId).add(rec);
        }
        return byCase;
    }

    // ------------------------------------------------------------------ aggregation

    private class Aggregator {
        DashboardResult result;
        List<Schema.DescribeFieldResult> fields;
        Filters f;
        Integer changedFieldIndex = -1;

        public Aggregator(
            DashboardResult result,
            List<Schema.DescribeFieldResult> fields,
            Filters f
        ) {
            this.result = result;
            this.fields = fields;
            this.f = f;
            for (Integer i = 0; i < fields.size(); i++) {
                if (
                    fields[i].getName().equalsIgnoreCase(f.changedField)
                ) {
                    changedFieldIndex = i;
                }
            }
        }

        /**
         * Skill changes for a case: reassignments and edits that changed a counted field. One
         * reassignment that changes Skill Practice and Skill Region together is one change.
         */
        public Integer relevantChanges(CaseSkillHistoryController.SkillHistory h) {
            Integer n = 0;
            for (CaseSkillHistoryController.ChangeEvent e : h.events) {
                if (e.kind == 'assigned') {
                    continue;
                }
                for (CaseSkillHistoryController.FieldChange ch : e.changes) {
                    if (ch.changed && counts(ch.fieldApiName)) {
                        n++;
                        break;
                    }
                }
            }
            return n;
        }

        public Boolean matches(CaseSkillHistoryController.SkillHistory h) {
            Integer n = relevantChanges(h);
            if (f.changeFilter == 'changed' && n < 1) {
                return false;
            }
            if (f.changeFilter == 'multiple' && n < 2) {
                return false;
            }
            if (f.changeFilter == 'unchanged' && n > 0) {
                return false;
            }
            if (f.minChanges != null && n < f.minChanges) {
                return false;
            }
            for (Integer i = 0; i < fields.size(); i++) {
                Set<String> wanted = f.currentValueSet(fields[i].getName());
                if (
                    !wanted.isEmpty() &&
                    !wanted.contains(h.fields[i].currentValue)
                ) {
                    return false;
                }
            }
            return true;
        }

        public Boolean counts(String fieldApiName) {
            return changedFieldIndex < 0 ||
                fields[changedFieldIndex].getName() == fieldApiName;
        }

        public void add(Case c, CaseSkillHistoryController.SkillHistory h) {
            CaseRow row = new CaseRow();
            row.caseId = c.Id;
            row.caseNumber = c.CaseNumber;
            row.subject = c.Subject;
            row.ownerName = c.Owner?.Name;
            row.caseCreatedDate = c.CreatedDate;
            row.recordTypeName = hasRecordTypes()
                ? (String) c.getSObject('RecordType')?.get('Name')
                : null;
            row.skillRecordCount = h.skillRecordCount;
            row.changeCount = relevantChanges(h);

            List<List<String>> paths = new List<List<String>>();
            for (CaseSkillHistoryController.FieldInfo info : h.fields) {
                row.currentValues.add(info.currentValue);
                row.fieldChangeCounts.add(info.changeCount);
                paths.add(new List<String>());
            }
            for (CaseSkillHistoryController.ChangeEvent e : h.events) {
                if (e.kind == 'assigned') {
                    row.firstAssignedDate = e.changedDate;
                }
                Boolean eventCounted = false;
                for (Integer i = 0; i < e.changes.size(); i++) {
                    CaseSkillHistoryController.FieldChange ch = e.changes[i];
                    Integer fi = indexOf(ch.fieldApiName);
                    if (fi < 0) {
                        continue;
                    }
                    if (e.kind == 'assigned') {
                        if (ch.newValue != null) {
                            paths[fi].add(ch.newValue);
                        }
                        continue;
                    }
                    if (!ch.changed) {
                        continue;
                    }
                    if (ch.newValue != null) {
                        paths[fi].add(ch.newValue);
                    }
                    if (!counts(ch.fieldApiName)) {
                        continue;
                    }
                    eventCounted = true;
                    result.changesByField[fi].count++;
                }
                if (eventCounted) {
                    row.lastChangeDate = e.changedDate;
                }
            }
            for (List<String> path : paths) {
                row.paths.add(formatPath(path));
            }

            result.casesWithSkills++;
            if (row.changeCount > 0) {
                result.casesChanged++;
            }
            if (row.changeCount > 1) {
                result.casesMultipleChanges++;
            }
            result.totalChanges += row.changeCount;
            result.rows.add(row);
        }

        public Integer indexOf(String apiName) {
            for (Integer i = 0; i < fields.size(); i++) {
                if (fields[i].getName() == apiName) {
                    return i;
                }
            }
            return -1;
        }
    }

    /** "HR → Finance → Sales"; long paths keep the first value and the last few. */
    @TestVisible
    private static String formatPath(List<String> values) {
        if (values.isEmpty()) {
            return '';
        }
        if (values.size() <= MAX_PATH_VALUES) {
            return String.join(values, ' → ');
        }
        List<String> tail = new List<String>();
        for (Integer i = values.size() - (MAX_PATH_VALUES - 2); i < values.size(); i++) {
            tail.add(values[i]);
        }
        return values[0] + ' → … → ' + String.join(tail, ' → ');
    }

    private static List<Case> sublist(List<Case> source, Integer size) {
        List<Case> out = new List<Case>();
        for (Integer i = 0; i < size && i < source.size(); i++) {
            out.add(source[i]);
        }
        return out;
    }

    private static List<String> fieldList(List<String> fieldApiNames) {
        return fieldApiNames == null || fieldApiNames.isEmpty()
            ? DEFAULT_FIELDS.split(',')
            : fieldApiNames;
    }

    private static AuraHandledException handled(String message) {
        AuraHandledException e = new AuraHandledException(message);
        e.setMessage(message);
        return e;
    }

    // ------------------------------------------------------------------ types

    public class Filters {
        public Date fromDate;
        public Date toDate;
        public List<String> recordTypeIds;
        /** any | changed | multiple | unchanged */
        public String changeFilter;
        public Integer minChanges;
        /** Count only changes to this field (API name); blank = any field. */
        public String changedField;
        /** Field API name -> current value labels to keep. */
        public Map<String, List<String>> currentValues;
        public String search;

        public void normalize() {
            if (toDate == null) {
                toDate = Date.today();
            }
            if (fromDate == null) {
                fromDate = toDate.addDays(-90);
            }
            if (fromDate > toDate) {
                Date swap = fromDate;
                fromDate = toDate;
                toDate = swap;
            }
            recordTypeIds = recordTypeIds == null
                ? new List<String>()
                : recordTypeIds;
            currentValues = currentValues == null
                ? new Map<String, List<String>>()
                : currentValues;
            changeFilter = String.isBlank(changeFilter) ? 'any' : changeFilter;
        }

        public Set<String> currentValueSet(String apiName) {
            for (String key : currentValues.keySet()) {
                if (key.equalsIgnoreCase(apiName) && currentValues.get(key) != null) {
                    return new Set<String>(currentValues.get(key));
                }
            }
            return new Set<String>();
        }
    }

    public class Option {
        @AuraEnabled
        public String label;
        @AuraEnabled
        public String value;
        public Option(String label, String value) {
            this.label = label;
            this.value = value;
        }
    }

    public class FieldOptions {
        @AuraEnabled
        public String apiName;
        @AuraEnabled
        public String label;
        @AuraEnabled
        public List<Option> values = new List<Option>();
    }

    public class FilterOptions {
        @AuraEnabled
        public List<Option> recordTypes = new List<Option>();
        @AuraEnabled
        public List<FieldOptions> fields = new List<FieldOptions>();
        @AuraEnabled
        public Boolean historyTracked;
    }

    public class Bucket {
        @AuraEnabled
        public String label;
        @AuraEnabled
        public Integer count;

        public Bucket(String label, Integer count) {
            this.label = label;
            this.count = count;
        }
    }

    public class CaseDetails {
        @AuraEnabled
        public Id caseId;
        @AuraEnabled
        public String caseNumber;
        @AuraEnabled
        public String subject;
        @AuraEnabled
        public Boolean historyTracked;
        @AuraEnabled
        public Integer skillRecordCount;
        @AuraEnabled
        public Integer totalChanges;
        @AuraEnabled
        public List<DetailField> fields = new List<DetailField>();
        /** Newest first. */
        @AuraEnabled
        public List<DetailEvent> events = new List<DetailEvent>();
    }

    public class DetailField {
        @AuraEnabled
        public String label;
        @AuraEnabled
        public String currentValue;
        @AuraEnabled
        public Datetime currentSince;
        @AuraEnabled
        public Integer changeCount;
    }

    public class DetailEvent {
        /** assigned (first skill record), reassigned (a later record) or updated (an edit). */
        @AuraEnabled
        public String kind;
        @AuraEnabled
        public Datetime changedDate;
        @AuraEnabled
        public String userName;
        @AuraEnabled
        public Id skillRecordId;
        @AuraEnabled
        public List<DetailChange> changes = new List<DetailChange>();
    }

    public class DetailChange {
        @AuraEnabled
        public String label;
        @AuraEnabled
        public String oldValue;
        @AuraEnabled
        public String newValue;
        /** False when a new skill record kept this field's value. */
        @AuraEnabled
        public Boolean changed;
    }

    public class CaseRow {
        @AuraEnabled
        public Id caseId;
        @AuraEnabled
        public String caseNumber;
        @AuraEnabled
        public String subject;
        @AuraEnabled
        public String recordTypeName;
        @AuraEnabled
        public String ownerName;
        @AuraEnabled
        public Datetime caseCreatedDate;
        @AuraEnabled
        public Integer skillRecordCount;
        /** Changes after first assignment (only to changedField when that filter is set). */
        @AuraEnabled
        public Integer changeCount;
        @AuraEnabled
        public Datetime firstAssignedDate;
        @AuraEnabled
        public Datetime lastChangeDate;
        /** Parallel to DashboardResult.fieldApiNames. */
        @AuraEnabled
        public List<String> currentValues = new List<String>();
        @AuraEnabled
        public List<String> paths = new List<String>();
        @AuraEnabled
        public List<Integer> fieldChangeCounts = new List<Integer>();
    }

    public class DashboardResult {
        @AuraEnabled
        public Date fromDate;
        @AuraEnabled
        public Date toDate;
        @AuraEnabled
        public Boolean historyTracked = false;
        /** More cases matched than the dashboard loads; narrow the filters. */
        @AuraEnabled
        public Boolean truncated = false;
        @AuraEnabled
        public Integer casesWithSkills = 0;
        @AuraEnabled
        public Integer casesChanged = 0;
        @AuraEnabled
        public Integer casesMultipleChanges = 0;
        @AuraEnabled
        public Integer totalChanges = 0;
        @AuraEnabled
        public List<String> fieldApiNames = new List<String>();
        @AuraEnabled
        public List<String> fieldLabels = new List<String>();
        @AuraEnabled
        public List<Bucket> changesByField = new List<Bucket>();
        @AuraEnabled
        public List<CaseRow> rows = new List<CaseRow>();
    }
}
