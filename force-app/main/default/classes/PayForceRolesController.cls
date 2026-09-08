/**
 * PayForceRolesController
 * -----------------------
 * Backs the User Roles and Profiles view: who holds GatewayForce access, which profile they sit on, and
 * granting or revoking that access without leaving the app.
 *
 * SHARING AND WHO SHOULD REACH THIS
 *   Declared `with sharing`, but sharing is not the real control here - PermissionSetAssignment and
 *   User are setup objects and are not governed by sharing rules. The real control is that this class
 *   is only exposed through the GatewayForce app, and the permission set that grants access to it is the
 *   same one it manages. Anyone who can open the Roles view can already grant that access. If this
 *   ever needs to be reachable by a narrower audience, add an explicit custom permission check to
 *   every write method rather than relying on the class being hard to find.
 *
 * SELF-LOCKOUT
 *   unassign refuses to remove the running user's own access. Without that guard, one careless click
 *   in this view takes away the ability to undo it.
 */
public with sharing class PayForceRolesController {
    /*
     * The API name, not the namespace. These sets deploy as PayForce_Admin_User and friends; the
     * GatewayForce namespace lives in NamespacePrefix and never appears in Name, so a LIKE on the
     * namespace matched nothing at all and every list built from it came back empty.
     */
    private static final String PAYFORCE_PREFIX = 'PayForce';
    private static final Integer USER_SEARCH_LIMIT = 50;

    /* The sets that grant this controller; losing one of these is what a lockout means. */
    private static final Set<String> ACCESS_GRANTING_SETS = new Set<String>{
        'PayForce_Full_Access',
        'PayForce_Admin_User'
    };

    // ------------------------------------------------------------------ wrappers

    public class PermissionSetSummary {
        @AuraEnabled public Id recordId;
        @AuraEnabled public String name;
        @AuraEnabled public String label;
        @AuraEnabled public String description;
        @AuraEnabled public Integer assignmentCount;
    }

    public class AssignmentRow {
        @AuraEnabled public Id userId;
        @AuraEnabled public Id assignmentId;
        @AuraEnabled public String name;
        @AuraEnabled public String username;
        @AuraEnabled public String email;
        @AuraEnabled public String profileName;
        @AuraEnabled public String initials;
        @AuraEnabled public Boolean isActive;
        @AuraEnabled public Boolean isCurrentUser;
        @AuraEnabled public Datetime assignedDate;
    }

    public class UserOption {
        @AuraEnabled public Id userId;
        @AuraEnabled public String name;
        @AuraEnabled public String username;
        @AuraEnabled public String profileName;
        @AuraEnabled public String initials;
    }

    public class ProfileSummary {
        @AuraEnabled public String profileName;
        @AuraEnabled public Integer userCount;
    }

    // ------------------------------------------------------------------ reads

    @AuraEnabled(cacheable=true)
    public static List<PermissionSetSummary> getPermissionSets() {
        try {
            Map<Id, PermissionSetSummary> byId = new Map<Id, PermissionSetSummary>();
            for (PermissionSet ps : [
                SELECT Id, Name, Label, Description
                FROM PermissionSet
                WHERE Name LIKE :(PAYFORCE_PREFIX + '%') AND IsOwnedByProfile = FALSE
                ORDER BY Label
                LIMIT 50
            ]) {
                PermissionSetSummary s = new PermissionSetSummary();
                s.recordId = ps.Id;
                s.name = ps.Name;
                s.label = ps.Label;
                s.description = ps.Description;
                s.assignmentCount = 0;
                byId.put(ps.Id, s);
            }
            if (byId.isEmpty()) {
                return new List<PermissionSetSummary>();
            }

            // One grouped query rather than a count per set.
            for (AggregateResult ar : [
                SELECT PermissionSetId pid, COUNT(Id) total
                FROM PermissionSetAssignment
                WHERE PermissionSetId IN :byId.keySet()
                GROUP BY PermissionSetId
            ]) {
                PermissionSetSummary s = byId.get((Id) ar.get('pid'));
                if (s != null) {
                    s.assignmentCount = (Integer) ar.get('total');
                }
            }
            return byId.values();
        } catch (Exception e) {
            throw asUserError(e, 'The GatewayForce permission sets could not be loaded.');
        }
    }

    @AuraEnabled(cacheable=true)
    public static List<AssignmentRow> getAssignments(String permissionSetName) {
        try {
            String setName = String.isBlank(permissionSetName) ? 'PayForce_Full_Access' : permissionSetName.trim();
            Id me = UserInfo.getUserId();
            List<AssignmentRow> rows = new List<AssignmentRow>();

            for (PermissionSetAssignment a : [
                SELECT Id, AssigneeId, SystemModstamp,
                       Assignee.Name, Assignee.Username, Assignee.Email,
                       Assignee.IsActive, Assignee.Profile.Name
                FROM PermissionSetAssignment
                WHERE PermissionSet.Name = :setName
                ORDER BY Assignee.Name
                LIMIT 500
            ]) {
                AssignmentRow r = new AssignmentRow();
                r.assignmentId = a.Id;
                r.userId = a.AssigneeId;
                r.name = a.Assignee.Name;
                r.username = a.Assignee.Username;
                r.email = a.Assignee.Email;
                r.profileName = a.Assignee.Profile == null ? null : a.Assignee.Profile.Name;
                r.isActive = a.Assignee.IsActive;
                r.isCurrentUser = (a.AssigneeId == me);
                r.assignedDate = a.SystemModstamp;
                r.initials = initialsFor(a.Assignee.Name);
                rows.add(r);
            }
            return rows;
        } catch (Exception e) {
            throw asUserError(e, 'The assignments could not be loaded.');
        }
    }

    /**
     * Active users who do NOT already hold the set. The exclusion is done with a semi-join so the
     * list stays correct no matter how many users the org has.
     */
    @AuraEnabled(cacheable=true)
    public static List<UserOption> getAssignableUsers(String searchTerm, String permissionSetName) {
        try {
            String setName = String.isBlank(permissionSetName) ? 'PayForce_Full_Access' : permissionSetName.trim();
            String term = String.isBlank(searchTerm) ? null : '%' + String.escapeSingleQuotes(searchTerm.trim()) + '%';

            List<User> found = (term == null)
                ? [
                    SELECT Id, Name, Username, Profile.Name
                    FROM User
                    WHERE IsActive = TRUE
                      AND UserType != 'Guest'
                      AND Id NOT IN (
                          SELECT AssigneeId FROM PermissionSetAssignment WHERE PermissionSet.Name = :setName
                      )
                    ORDER BY Name
                    LIMIT :USER_SEARCH_LIMIT
                  ]
                : [
                    SELECT Id, Name, Username, Profile.Name
                    FROM User
                    WHERE IsActive = TRUE
                      AND UserType != 'Guest'
                      AND (Name LIKE :term OR Username LIKE :term)
                      AND Id NOT IN (
                          SELECT AssigneeId FROM PermissionSetAssignment WHERE PermissionSet.Name = :setName
                      )
                    ORDER BY Name
                    LIMIT :USER_SEARCH_LIMIT
                  ];

            List<UserOption> options = new List<UserOption>();
            for (User u : found) {
                UserOption o = new UserOption();
                o.userId = u.Id;
                o.name = u.Name;
                o.username = u.Username;
                o.profileName = u.Profile == null ? null : u.Profile.Name;
                o.initials = initialsFor(u.Name);
                options.add(o);
            }
            return options;
        } catch (Exception e) {
            throw asUserError(e, 'The user list could not be loaded.');
        }
    }

    @AuraEnabled(cacheable=true)
    public static List<ProfileSummary> getProfileSummary() {
        try {
            List<ProfileSummary> out = new List<ProfileSummary>();
            for (AggregateResult ar : [
                SELECT Assignee.Profile.Name pname, COUNT(Id) total
                FROM PermissionSetAssignment
                WHERE PermissionSet.Name LIKE :(PAYFORCE_PREFIX + '%')
                GROUP BY Assignee.Profile.Name
                ORDER BY COUNT(Id) DESC
                LIMIT 50
            ]) {
                ProfileSummary p = new ProfileSummary();
                p.profileName = (String) ar.get('pname');
                p.userCount = (Integer) ar.get('total');
                out.add(p);
            }
            return out;
        } catch (Exception e) {
            throw asUserError(e, 'The profile summary could not be loaded.');
        }
    }

    // ------------------------------------------------------------------ writes

    @AuraEnabled
    public static Id assign(Id userId, String permissionSetName) {
        String setName = String.isBlank(permissionSetName) ? 'PayForce_Full_Access' : permissionSetName.trim();
        try {
            Id psId = permissionSetIdFor(setName);

            List<PermissionSetAssignment> already = [
                SELECT Id FROM PermissionSetAssignment
                WHERE AssigneeId = :userId AND PermissionSetId = :psId
                LIMIT 1
            ];
            if (!already.isEmpty()) {
                return already[0].Id;
            }

            PermissionSetAssignment a = new PermissionSetAssignment(AssigneeId = userId, PermissionSetId = psId);
            insert a;
            PayForceAuditLogger.log('Other', userId, 'User', 'Granted ' + setName + '.');
            return a.Id;
        } catch (DmlException e) {
            throw new AuraHandledException(e.getDmlMessage(0));
        } catch (AuraHandledException e) {
            throw e;
        } catch (Exception e) {
            throw asUserError(e, 'That access could not be granted.');
        }
    }

    @AuraEnabled
    public static void unassign(Id userId, String permissionSetName) {
        String setName = String.isBlank(permissionSetName) ? 'PayForce_Full_Access' : permissionSetName.trim();

        /*
         * Self-removal is blocked only for the sets that can lock you out of this screen.
         *
         * PayForce_Full_Access and PayForce_Admin_User are the only two granting PayForceRolesController,
         * so losing either takes away the ability to undo it. The guard used to cover every set,
         * which meant an admin who granted themselves Read Only had no way to take it back.
         */
        if (userId == UserInfo.getUserId() && ACCESS_GRANTING_SETS.contains(setName)) {
            throw new AuraHandledException(
                'You cannot remove your own ' + setName + ' access - it is what lets you manage access at all.'
            );
        }
        try {
            List<PermissionSetAssignment> rows = [
                SELECT Id FROM PermissionSetAssignment
                WHERE AssigneeId = :userId AND PermissionSet.Name = :setName
                LIMIT 1
            ];
            if (rows.isEmpty()) {
                return;
            }
            delete rows;
            PayForceAuditLogger.log('Other', userId, 'User', 'Revoked ' + setName + '.');
        } catch (AuraHandledException e) {
            throw e;
        } catch (Exception e) {
            throw asUserError(e, 'That access could not be revoked.');
        }
    }

    // ------------------------------------------------------------------ helpers

    private static Id permissionSetIdFor(String setName) {
        List<PermissionSet> sets = [SELECT Id FROM PermissionSet WHERE Name = :setName LIMIT 1];
        if (sets.isEmpty()) {
            throw new AuraHandledException('The permission set ' + setName + ' does not exist in this org.');
        }
        return sets[0].Id;
    }

    @TestVisible
    private static String initialsFor(String fullName) {
        if (String.isBlank(fullName)) {
            return '?';
        }
        List<String> parts = fullName.trim().split('\\s+');
        String first = parts[0].substring(0, 1);
        String last = (parts.size() > 1) ? parts[parts.size() - 1].substring(0, 1) : '';
        return (first + last).toUpperCase();
    }

    private static AuraHandledException asUserError(Exception e, String userMessage) {
        System.debug(LoggingLevel.ERROR, 'PayForceRolesController: ' + e.getTypeName() + ' - ' + e.getMessage());
        AuraHandledException ex = new AuraHandledException(userMessage);
        ex.setMessage(userMessage);
        return ex;
    }
}