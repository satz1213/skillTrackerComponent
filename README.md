# Case Skill Tracker

A Lightning Web Component dashboard (`caseSkillDashboard`) that shows the skill history of **open cases**: how each case's **Skill Practice**, **Skill Region** and **Skill Priority** changed over time, with filters and a paginated case table. It is built for the Home page or an App page.

## What it reads

| Object / field | Use |
| --- | --- |
| `Case_Skill__c` | One record per skill assignment for a case |
| `Case_Skill__c.Tracking_Case_Id__c` | Text field holding the case's 15- or 18-character Id (the link to Case) |
| `Case_Skill__c.Skill_Practice__c` | Skill practice (the skill itself) |
| `Case_Skill__c.Skill_Region__c` | Skill region |
| `Case_Skill__c.Skill_Priority__c` | Skill priority (for example P-Escalated, P1, P2, P3) |
| `Case_Skill__History` | Optional: in-place edits, when field history tracking is on for Case Skill |

A case's **newest** Case Skill record holds its current values. A new Case Skill record for a case counts as a skill change, and so does a tracked edit to an existing record. Closed cases are never shown.

No objects or fields are created: the component uses the fields above as they already exist in the org.

## Dashboard

- **Filters:** date range (skill activity), current Skill Priority, record type, Skill Practice, Skill Region, skill changes (any, changed at least once, multiple changes, never changed), changed field, and case number or subject search.
- **Summary:** open cases with skill records, cases with a skill change, cases with multiple changes, total changes, and changes per field.
- **Table:** 10 cases per page. Columns: case, subject, record type, owner, current value and change history for each field, change count and last change date. Columns sort; Skill Priority sorts P-Escalated, then P1, P2, P3.
- **View details:** a button on each row opens the case's full skill history: current Skill Practice, Skill Region and Skill Priority, then every assignment, reassignment and tracked edit (newest first) with old → new values, date, user and a link to the skill record.

## Case record page component

`caseSkillHistory` (**Case Skill History** in Lightning App Builder) goes on the Case record page. It shows the case's current Skill Practice, Skill Region and Skill Priority, each with the date it took that value. When the skill has changed, a **Show history (N changes)** link expands the full history, newest first: every assignment, reassignment and tracked edit, with old → new values, date and user. It reloads when the case is saved, and has no App Builder settings.

## Files

```
force-app/main/default/
  lwc/caseSkillDashboard/                      the dashboard component
  lwc/caseSkillHistory/                        the Case record page component
  classes/CaseSkillDashboardController.cls     dashboard data and filter options
  classes/CaseSkillHistoryController.cls       per-case skill history logic
  classes/*Test.cls                            Apex tests
  permissionsets/Case_Skill_Dashboard_Access   access to the Apex classes
manifest/client-package.xml                    the deploy manifest
```

## Deploy

```
sf project deploy start --manifest manifest/client-package.xml --target-org <alias> \
  --test-level RunSpecifiedTests --tests CaseSkillDashboardControllerTest --tests CaseSkillHistoryControllerTest
```

Then:

1. Assign the **Case Skill Dashboard Access** permission set to dashboard users. They also need read access to Case, Case Skill, and the Skill Practice, Skill Region, Skill Priority and Tracking Case Id fields.
2. Add **Case Skill History Dashboard** to a Home page or App page, and **Case Skill History** to the Case record page, in Lightning App Builder.
3. Optional: turn on field history tracking for Skill Practice, Skill Region and Skill Priority on Case Skill, so that edits to existing records count as changes.

### Test requirements

The tests create Cases with only a Subject, and Case Skill records with only Tracking Case Id, Skill Region and Skill Practice set. They take values from the org's own picklists, so Skill Region needs at least 2 active values and Skill Practice at least 3. A validation rule, required field or automation that blocks those inserts will fail the tests.

## Component settings (App Builder)

The tracked fields (Skill Practice, Skill Region, Skill Priority) are fixed in the component, so no page setting can change them. The settings are:

| Setting | Default |
| --- | --- |
| Title | Case Skill History |
| Cases per page | 10 |
