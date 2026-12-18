/**
 * Field values are taken from each field's own picklist (or made up for text fields), so the
 * tests run whatever Skill Region / Skill Practice values the org uses.
 */
@IsTest
private class CaseSkillDashboardControllerTest {
    private static final List<String> FIELDS = new List<String>{
        'Skill_Region__c',
        'Skill_Practice__c'
    };

    private class Fixture {
        Case changed;
        Case unchanged;
    }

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

    private static String label(String fieldName, Integer i) {
        Schema.DescribeFieldResult dfr = describe(fieldName);
        String v = value(fieldName, i);
        for (Schema.PicklistEntry e : dfr.getPicklistValues()) {
            if (e.getValue() == v) {
                return e.getLabel();
            }
        }
        return v;
    }

    private static Schema.DescribeFieldResult describe(String fieldName) {
        return Schema.SObjectType.Case_Skill__c.fields.getMap().get(fieldName).getDescribe();
    }

    private static SObject skill(String trackingId, Integer region, Integer practice) {
        SObject s = Schema.getGlobalDescribe().get('Case_Skill__c').newSObject();
        s.put(CaseSkillHistoryController.TRACKING_FIELD, trackingId);
        s.put('Skill_Region__c', value('Skill_Region__c', region));
        s.put('Skill_Practice__c', value('Skill_Practice__c', practice));
        return s;
    }

    /**
     * Case A: practice 0 -> 1, then region 0 -> 1 with practice 1 -> 2 together (two changes).
     * Case B: one skill record, never changed.
     */
    private static Fixture setup() {
        Fixture fx = new Fixture();
        fx.changed = new Case(Subject = 'Dashboard changed case');
        fx.unchanged = new Case(Subject = 'Dashboard steady case');
        insert new List<Case>{ fx.changed, fx.unchanged };
        // Remove skill records that automation may create for a new case.
        Set<String> tracking = new Set<String>();
        tracking.addAll(CaseSkillHistoryController.trackingIds(fx.changed.Id));
        tracking.addAll(CaseSkillHistoryController.trackingIds(fx.unchanged.Id));
        delete Database.queryWithBinds(
            'SELECT Id FROM Case_Skill__c WHERE ' + CaseSkillHistoryController.TRACKING_FIELD + ' IN :tracking',
            new Map<String, Object>{ 'tracking' => tracking },
            AccessLevel.SYSTEM_MODE
        );

        Datetime now = Datetime.now();
        List<SObject> skills = new List<SObject>{
            skill(fx.changed.Id, 0, 0),
            skill(fx.changed.Id, 0, 1),
            skill(String.valueOf(fx.changed.Id).left(15), 1, 2),
            skill(fx.unchanged.Id, 0, 0)
        };
        insert skills;
        Test.setCreatedDate(skills[0].Id, now.addDays(-5));
        Test.setCreatedDate(skills[1].Id, now.addDays(-3));
        Test.setCreatedDate(skills[2].Id, now.addDays(-1));
        Test.setCreatedDate(skills[3].Id, now.addDays(-2));
        return fx;
    }

    private static CaseSkillDashboardController.DashboardResult run(Map<String, Object> filters) {
        return CaseSkillDashboardController.getDashboard(JSON.serialize(filters), FIELDS);
    }

    @IsTest
    static void summarisesOpenCases() {
        Fixture fx = setup();
        Test.startTest();
        CaseSkillDashboardController.DashboardResult r = run(new Map<String, Object>());
        Test.stopTest();

        Assert.areEqual(2, r.casesWithSkills);
        Assert.areEqual(1, r.casesChanged);
        Assert.areEqual(1, r.casesMultipleChanges);
        Assert.areEqual(2, r.totalChanges, 'a reassignment changing two fields is one change');
        Assert.areEqual(1, r.changesByField[0].count, 'Skill Region changed once');
        Assert.areEqual(2, r.changesByField[1].count, 'Skill Practice changed twice');

        CaseSkillDashboardController.CaseRow changedRow;
        for (CaseSkillDashboardController.CaseRow row : r.rows) {
            if (row.caseId == fx.changed.Id) {
                changedRow = row;
            }
        }
        Assert.isNotNull(changedRow);
        Assert.areEqual(3, changedRow.skillRecordCount, '15- and 18-char Ids both match');
        Assert.areEqual(
            label('Skill_Practice__c', 0) + ' → ' + label('Skill_Practice__c', 1) + ' → ' + label('Skill_Practice__c', 2),
            changedRow.paths[1]
        );
        Assert.areEqual(label('Skill_Region__c', 1), changedRow.currentValues[0], 'newest record is current');
        Assert.isNotNull(changedRow.lastChangeDate);
        Assert.isNotNull(changedRow.firstAssignedDate);
    }

    @IsTest
    static void appliesSkillFilters() {
        Fixture fx = setup();
        Test.startTest();
        CaseSkillDashboardController.DashboardResult unchanged = run(new Map<String, Object>{ 'changeFilter' => 'unchanged' });
        CaseSkillDashboardController.DashboardResult multiple = run(new Map<String, Object>{ 'changeFilter' => 'multiple' });
        CaseSkillDashboardController.DashboardResult regionOnly = run(
            new Map<String, Object>{ 'changeFilter' => 'changed', 'changedField' => 'Skill_Region__c' }
        );
        CaseSkillDashboardController.DashboardResult currentPriority = run(
            new Map<String, Object>{
                'currentValues' => new Map<String, Object>{
                    'Skill_Practice__c' => new List<String>{ label('Skill_Practice__c', 0) }
                }
            }
        );
        CaseSkillDashboardController.DashboardResult minThree = run(new Map<String, Object>{ 'minChanges' => 3 });
        Test.stopTest();

        Assert.areEqual(1, unchanged.rows.size());
        Assert.areEqual(fx.unchanged.Id, unchanged.rows[0].caseId);
        Assert.areEqual(1, multiple.rows.size());
        Assert.areEqual(fx.changed.Id, multiple.rows[0].caseId);
        Assert.areEqual(1, regionOnly.rows.size());
        Assert.areEqual(1, regionOnly.rows[0].changeCount, 'only the Skill Region change counts');
        Assert.areEqual(1, currentPriority.rows.size());
        Assert.areEqual(fx.unchanged.Id, currentPriority.rows[0].caseId);
        Assert.areEqual(0, minThree.rows.size());
    }

    @IsTest
    static void appliesCaseFiltersAndLimits() {
        Fixture fx = setup();
        String caseNumber = [SELECT CaseNumber FROM Case WHERE Id = :fx.changed.Id].CaseNumber;
        Test.startTest();
        CaseSkillDashboardController.DashboardResult bySearch = run(new Map<String, Object>{ 'search' => caseNumber });
        CaseSkillDashboardController.DashboardResult oldRange = run(
            new Map<String, Object>{ 'fromDate' => Date.today().addYears(-2), 'toDate' => Date.today().addYears(-3) }
        );
        CaseSkillDashboardController.maxCases = 1;
        CaseSkillDashboardController.DashboardResult capped = run(new Map<String, Object>());
        Test.stopTest();

        Assert.areEqual(1, bySearch.rows.size());
        Assert.areEqual(0, oldRange.rows.size(), 'from/to are swapped when reversed; nothing that old');
        Assert.isTrue(capped.truncated);
        Assert.areEqual(1, capped.rows.size());
    }

    @IsTest
    static void leavesOutClosedCases() {
        Fixture fx = setup();
        String closed = [SELECT ApiName FROM CaseStatus WHERE IsClosed = true LIMIT 1].ApiName;
        update new Case(Id = fx.changed.Id, Status = closed);
        Test.startTest();
        CaseSkillDashboardController.DashboardResult r = run(new Map<String, Object>());
        Test.stopTest();

        Assert.areEqual(1, r.rows.size(), 'the closed case is not loaded');
        Assert.areEqual(fx.unchanged.Id, r.rows[0].caseId);
    }

    @IsTest
    static void returnsOneCaseHistoryNewestFirst() {
        Fixture fx = setup();
        Test.startTest();
        CaseSkillDashboardController.CaseDetails d = CaseSkillDashboardController.getCaseHistory(fx.changed.Id, FIELDS);
        Test.stopTest();

        Assert.isNotNull(d.caseNumber);
        Assert.areEqual(3, d.skillRecordCount);
        Assert.areEqual(3, d.events.size());
        Assert.areEqual('reassigned', d.events[0].kind, 'newest first');
        Assert.areEqual('assigned', d.events[2].kind);
        Assert.areEqual(label('Skill_Practice__c', 1), d.events[0].changes[1].oldValue);
        Assert.areEqual(label('Skill_Practice__c', 2), d.events[0].changes[1].newValue);
        Assert.areEqual(label('Skill_Region__c', 1), d.fields[0].currentValue);
        Assert.areEqual(2, d.fields[1].changeCount);
        Assert.isNotNull(d.events[0].userName);

        try {
            CaseSkillDashboardController.getCaseHistory(UserInfo.getUserId(), FIELDS);
            Assert.fail('expected an exception for a non-Case Id');
        } catch (AuraHandledException e) {
            Assert.isTrue(e.getMessage().contains('Case Id'));
        }
        try {
            CaseSkillDashboardController.getCaseHistory(fx.changed.Id, new List<String>{ 'Nope__c' });
            Assert.fail('expected an exception when no field resolves');
        } catch (AuraHandledException e) {
            Assert.isTrue(e.getMessage().contains('fields'));
        }
    }

    @IsTest
    static void returnsFilterOptions() {
        CaseSkillDashboardController.FilterOptions options = CaseSkillDashboardController.getFilterOptions(null);
        Set<String> names = new Set<String>();
        for (CaseSkillDashboardController.FieldOptions f : options.fields) {
            names.add(f.apiName);
        }
        Assert.isTrue(names.contains('Skill_Practice__c'), 'Skill Practice is a default field');
        Assert.isTrue(names.contains('Skill_Region__c'), 'Skill Region is a default field');
        Assert.areEqual('Skill_Practice__c', options.fields[0].apiName, 'Skill Practice comes first');
        Assert.isNotNull(options.historyTracked);
    }

    @IsTest
    static void helpers() {
        Assert.areEqual('', CaseSkillDashboardController.formatPath(new List<String>()));
        Assert.areEqual(
            'a → … → e → f → g → h',
            CaseSkillDashboardController.formatPath(new List<String>{ 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h' })
        );
        try {
            CaseSkillDashboardController.getDashboard(null, new List<String>{ 'Nope__c' });
            Assert.fail('expected an exception');
        } catch (AuraHandledException e) {
            Assert.isTrue(e.getMessage().contains('fields'));
        }
    }
}
