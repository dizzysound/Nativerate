//
//  CurrentUser.swift
//  Nativerate
//
//  Created by Vincent Neo on 23/4/22.
//

import CoreServices
import Darwin
import Foundation

class User {

    static let current = User()

    private func getUser() throws -> CSIdentity {
        let query = CSIdentityQueryCreateForCurrentUser(kCFAllocatorDefault).takeRetainedValue()
        let flags = CSIdentityQueryFlags()
        guard CSIdentityQueryExecute(query, flags, nil) else { throw QueryError.queryExecutionFailed }

        guard let users = CSIdentityQueryCopyResults(query).takeRetainedValue() as? [CSIdentity],
              let currentUser = users.first else {
            throw QueryError.queriedWithoutResult
        }
        return currentUser
    }

    private func getAdminGroup() throws -> CSIdentity {
        let privilegeGroup = "admin" as CFString
        // CSGetDefaultIdentityAuthority follows the CoreFoundation Get Rule (unretained singleton).
        let authority = CSGetDefaultIdentityAuthority().takeUnretainedValue()
        let query = CSIdentityQueryCreateForName(kCFAllocatorDefault,
                                                 privilegeGroup,
                                                 kCSIdentityQueryStringEquals,
                                                 kCSIdentityClassGroup,
                                                 authority).takeRetainedValue()
        let flags = CSIdentityQueryFlags()

        guard CSIdentityQueryExecute(query, flags, nil) else { throw QueryError.queryExecutionFailed }
        guard let groups = CSIdentityQueryCopyResults(query).takeRetainedValue() as? [CSIdentity],
              let adminGroup = groups.first else {
            throw QueryError.queriedWithoutResult
        }
        return adminGroup
    }

    /// Checks whether the current user belongs to the macOS `admin` group.
    /// Uses POSIX `getgrnam("admin")` + `getgroups` / `getgrouplist` first (instant, local, zero CF
    /// retain/release issues) and falls back to `CSIdentity` (with safe Get-Rule unretained authority) if needed.
    func isAdmin() throws -> Bool {
        if let posixResult = Self.isAdminViaPOSIX() {
            return posixResult
        }
        let user = try self.getUser()
        let group = try self.getAdminGroup()
        return CSIdentityIsMemberOfGroup(user, group)
    }

    private static func isAdminViaPOSIX() -> Bool? {
        guard let grp = getgrnam("admin") else { return nil }
        let adminGid = grp.pointee.gr_gid
        if getgid() == adminGid || getegid() == adminGid { return true }
        let count = getgroups(0, nil)
        if count > 0 {
            var gids = [gid_t](repeating: 0, count: Int(count))
            let got = getgroups(count, &gids)
            if got > 0, gids.prefix(Int(got)).contains(adminGid) { return true }
        }
        guard let pw = getpwuid(getuid()), let name = pw.pointee.pw_name else { return nil }
        var ngroups: Int32 = 64
        var groups = [Int32](repeating: 0, count: Int(ngroups))
        if getgrouplist(name, Int32(pw.pointee.pw_gid), &groups, &ngroups) == -1 && ngroups > 64 {
            groups = [Int32](repeating: 0, count: Int(ngroups))
            _ = getgrouplist(name, Int32(pw.pointee.pw_gid), &groups, &ngroups)
        }
        if ngroups > 0 {
            return groups.prefix(Int(ngroups)).contains(Int32(adminGid))
        }
        return nil
    }

    enum QueryError: Error {
        case queryExecutionFailed
        case queriedWithoutResult
    }
}
