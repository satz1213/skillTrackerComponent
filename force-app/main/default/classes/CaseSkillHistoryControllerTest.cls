/**
 * Field history rows are not written inside Apex tests, so edits are tested by passing synthetic
 * history rows to build(). Field values are taken from each field's own picklist (or made up for
 * text fields), so the tests run whatever values the org uses.
 */
@IsTest
private class CaseSkillHistoryControllerTest {
    private static final List<String> FIELDS = new List<String>{
        'Skill_Region__c',
        'Skill_Practice__c'
    };

    /** A valid value for the field: its i-th active picklist value, or text. */
    private static String value(String fieldName, Integer i) {
        Schema.DescribeFieldResult dfr = describe(fieldName);
        if (
            dfr.getType() == Schema.DisplayType.PICKLIST ||
            dfr.getType() == Schema.DisplayType.MULTIPICKLIST
        ) {
            List<String> values = new List<String>();
            for (Schema.PicklistEntry e : dfr.getPicklistValues()) {
                if (e.isActive()) {
                    values.add(e.getValue());
                }
            }
            return values[Math.mod(i, values.size())];
        }
        return 'Value ' + i;
    }

    /** What the dashboard shows for value(fieldName, i). */
    private static String label(String fieldName, Integer i) {
        return CaseSkillHistoryController.formatValue(value(fieldName, i), describe(fieldName));
    }

    private static Schema.DescribeFieldResult describe(String fieldName) {
        return Schema.SObjectType.Case_Skill__c.fields.getMap().get(fieldName).getDescribe();
    }

    private static Case newCase() {
        Case c = new Case(Subject = 'Skill history test');
        insert c;
        // Remove skill records that automation may create for a new case.
        delete skillRecords(c.Id, 'Id');
        return c;
    }

    private static List<SObject> skillRecords(Id caseId, String selectList) {
        return Database.queryWithBinds(
            'SELECT ' +
                selectList +
                ' FROM Case_Skill__c WHERE ' +
                CaseSkillHistoryController.TRACKING_FIELD +
                ' IN :trackingIds ORDER BY CreatedDate ASC, Id ASC',
            new Map<String, Object>{ 'trackingIds' => CaseSkillHistoryController.trackingIds(caseId) },
            AccessLevel.SYSTEM_MODE
        );
    }

    private static SObject newSkill(String trackingId, Integer region, Integer practice, Datetime createdAt) {
        SObject s = Schema.getGlobalDescribe().get('Case_Skill__c').newSObject();
        s.put(CaseSkillHistoryController.TRACKING_FIELD, trackingId);
        s.put('Skill_Region__c', value('Skill_Region__c', region));
        s.put('Skill_Practice__c', value('Skill_Practice__c', practice));
        insert s;
        Test.setCreatedDate(s.Id, createdAt);
        return s;
    }

    private static List<SObject> reload(Id caseId) {
        Set<String> selectList = CaseSkillHistoryController.selectFields(
            CaseSkillHistoryController.resolveFields(FIELDS)
        );
        return skillRecords(caseId, String.join(new List<String>(selectList), ', '));
    }

    @IsTest
    static void newRecordsBecomeAssignedThenReassigned() {
        Case c = newCase();
        Datetime t0 = Datetime.now().addDays(-3);
        newSkill(c.Id, 0, 0, t0);
        // A 15-character Id in the tracking field must match too.
        newSkill(String.valueOf(c.Id).left(15), 0, 1, t0.addDays(1));

        CaseSkillHistoryController.SkillHistory h = CaseSkillHistoryController.build(
            CaseSkillHistoryController.resolveFields(FIELDS),
            reload(c.Id),
            new List<CaseSkillHistoryController.HistoryRow>()
        );

        Assert.areEqual(2, h.skillRecordCount);
        Assert.areEqual(2, h.events.size());
        Assert.areEqual('assigned', h.events[0].kind);
        Assert.areEqual('reassigned', h.events[1].kind);
        Assert.areEqual(1, h.totalChanges, 'only Skill Practice changed');
        Assert.isFalse(h.events[1].changes[0].changed, 'Skill Region kept its value');
        Assert.isTrue(h.events[1].changes[1].changed);
        Assert.areEqual(label('Skill_Practice__c', 0), h.events[1].changes[1].oldValue);
        Assert.areEqual(label('Skill_Practice__c', 1), h.fields[1].currentValue, 'newest record is current');
        Assert.areEqual(1, h.fields[1].changeCount);
    }

    @IsTest
    static void historyEditsAreMergedInOrder() {
        Case c = newCase();
        Datetime t0 = Datetime.now().addDays(-5);
        SObject first = newSkill(c.Id, 1, 1, t0);
        newSkill(c.Id, 1, 2, t0.addDays(3));
        Id userId = UserInfo.getUserId();
        // The first record started as region 0 / practice 0 and was edited a day later.
        List<CaseSkillHistoryController.HistoryRow> rows = new List<CaseSkillHistoryController.HistoryRow>{
            new CaseSkillHistoryController.HistoryRow(first.Id, 'Skill_Region__c', value('Skill_Region__c', 0), value('Skill_Region__c', 1), t0.addDays(1), userId, 'Agent A'),
            new CaseSkillHistoryController.HistoryRow(first.Id, 'Skill_Practice__c', value('Skill_Practice__c', 0), value('Skill_Practice__c', 1), t0.addDays(1), userId, 'Agent A'),
            new CaseSkillHistoryController.HistoryRow(first.Id, 'Other__c', 'x', 'y', t0.addDays(2), userId, 'Agent A')
        };

        CaseSkillHistoryController.SkillHistory h = CaseSkillHistoryController.build(
            CaseSkillHistoryController.resolveFields(FIELDS),
            reload(c.Id),
            rows
        );

        Assert.areEqual(3, h.events.size(), 'assigned, one edit, reassigned');
        Assert.areEqual(label('Skill_Region__c', 0), h.events[0].changes[0].newValue, 'starting value comes from history');
        Assert.areEqual('updated', h.events[1].kind);
        Assert.areEqual(2, h.events[1].changes.size(), 'rows from one save are grouped');
        Assert.areEqual('reassigned', h.events[2].kind);
        Assert.areEqual(3, h.totalChanges);
        Assert.areEqual(label('Skill_Practice__c', 2), h.fields[1].currentValue);
    }

    private static SObject newBlankSkill(String trackingId, Integer region, Datetime createdAt) {
        SObject s = Schema.getGlobalDescribe().get('Case_Skill__c').newSObject();
        s.put(CaseSkillHistoryController.TRACKING_FIELD, trackingId);
        s.put('Skill_Region__c', value('Skill_Region__c', region));
        insert s;
        Test.setCreatedDate(s.Id, createdAt);
        return s;
    }

    /** P1, then a new record created blank and filled in with P2: one change, P1 -> P2. */
    @IsTest
    static void blankValueIsNotAChange() {
        Case c = newCase();
        Datetime t0 = Datetime.now().addDays(-3);
        newSkill(c.Id, 0, 0, t0);
        SObject blank = newBlankSkill(c.Id, 0, t0.addDays(1));
        Id userId = UserInfo.getUserId();
        List<CaseSkillHistoryController.HistoryRow> rows = new List<CaseSkillHistoryController.HistoryRow>{
            new CaseSkillHistoryController.HistoryRow(blank.Id, 'Skill_Practice__c', null, value('Skill_Practice__c', 1), t0.addDays(1).addMinutes(1), userId, 'Flow')
        };

        CaseSkillHistoryController.SkillHistory h = CaseSkillHistoryController.build(
            CaseSkillHistoryController.resolveFields(FIELDS),
            reload(c.Id),
            rows
        );

        Assert.areEqual(1, h.totalChanges, 'the blank step is not counted');
        Assert.areEqual(3, h.events.size(), 'assigned, reassigned (no change), updated');
        Assert.isFalse(h.events[1].changes[1].changed, 'a record created blank keeps the previous value');
        Assert.areEqual(label('Skill_Practice__c', 0), h.events[1].changes[1].newValue);
        Assert.areEqual('updated', h.events[2].kind);
        Assert.areEqual(label('Skill_Practice__c', 0), h.events[2].changes[0].oldValue, 'compared with the last real value, not Blank');
        Assert.areEqual(label('Skill_Practice__c', 1), h.events[2].changes[0].newValue);
        Assert.areEqual(label('Skill_Practice__c', 1), h.fields[1].currentValue);
    }

    /** First record created blank, then filled in: that is the assignment, not a change. Clearing is ignored. */
    @IsTest
    static void firstValueFilledInLaterIsTheAssignment() {
        Case c = newCase();
        Datetime t0 = Datetime.now().addDays(-3);
        SObject first = newBlankSkill(c.Id, 0, t0);
        newSkill(c.Id, 0, 1, t0.addDays(1));
        Id userId = UserInfo.getUserId();
        List<CaseSkillHistoryController.HistoryRow> rows = new List<CaseSkillHistoryController.HistoryRow>{
            new CaseSkillHistoryController.HistoryRow(first.Id, 'Skill_Practice__c', null, value('Skill_Practice__c', 0), t0.addMinutes(1), userId, 'Flow'),
            new CaseSkillHistoryController.HistoryRow(first.Id, 'Skill_Practice__c', value('Skill_Practice__c', 0), value('Skill_Practice__c', 0), t0.addMinutes(2), userId, 'Flow'),
            new CaseSkillHistoryController.HistoryRow(first.Id, 'Skill_Practice__c', value('Skill_Practice__c', 0), null, t0.addMinutes(3), userId, 'Flow')
        };

        CaseSkillHistoryController.SkillHistory h = CaseSkillHistoryController.build(
            CaseSkillHistoryController.resolveFields(FIELDS),
            reload(c.Id),
            rows
        );

        Assert.areEqual(2, h.events.size(), 'assigned and reassigned only');
        Assert.areEqual(label('Skill_Practice__c', 0), h.events[0].changes[1].newValue, 'filled-in value belongs to the assignment');
        Assert.areEqual(1, h.totalChanges, 'only the reassignment counts');
        Assert.areEqual(label('Skill_Practice__c', 0), h.events[1].changes[1].oldValue);
    }

    @IsTest
    static void resolvesFieldsAndIds() {
        List<Schema.DescribeFieldResult> fields = CaseSkillHistoryController.resolveFields(
            new List<String>{ 'Skill_Region__c', ' skill_region__c ', 'Nope__c', null, 'Skill_Practice__c' }
        );
        Assert.areEqual(2, fields.size(), 'duplicates and unknown fields are dropped');
        Assert.areEqual(0, CaseSkillHistoryController.resolveFields(null).size());
        Assert.isTrue(CaseSkillHistoryController.selectFields(fields).contains(CaseSkillHistoryController.TRACKING_FIELD));

        Case c = new Case(Subject = 'Id test');
        insert c;
        Assert.areEqual(c.Id, CaseSkillHistoryController.toCaseId(String.valueOf(c.Id).left(15)));
        Assert.areEqual(2, CaseSkillHistoryController.trackingIds(c.Id).size());
        Assert.isNull(CaseSkillHistoryController.toCaseId('not an id'));
        Assert.isNull(CaseSkillHistoryController.toCaseId('  '));
        Assert.isNull(CaseSkillHistoryController.toCaseId(UserInfo.getUserId()));
        Assert.isNull(CaseSkillHistoryController.toCaseId('zzzzzzzzzzzzzzz'));
    }

    @IsTest
    static void formatsValuesAndReadsHistory() {
        Schema.DescribeFieldResult text = Schema.SObjectType.Case_Skill__c.fields.Name;
        Assert.isNull(CaseSkillHistoryController.formatValue(null, text));
        Assert.isNull(CaseSkillHistoryController.formatValue('  ', text));
        Assert.areEqual('Yes', CaseSkillHistoryController.formatValue(true, text));
        Assert.areEqual(Date.today().format(), CaseSkillHistoryController.formatValue(Date.today(), text));
        Assert.isNotNull(CaseSkillHistoryController.formatValue(Datetime.now(), text));
        Assert.areEqual('42', CaseSkillHistoryController.formatValue(42, text));

        if (CaseSkillHistoryController.isHistoryTracked()) {
            Case c = newCase();
            SObject s = newSkill(c.Id, 0, 0, Datetime.now());
            Assert.isNotNull(
                CaseSkillHistoryController.queryHistory(
                    new Set<Id>{ s.Id },
                    CaseSkillHistoryController.resolveFields(FIELDS),
                    100
                )
            );
        }
    }
}
