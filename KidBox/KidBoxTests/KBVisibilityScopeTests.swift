//
//  KBVisibilityScopeTests.swift
//  KidBox
//

import XCTest
@testable import KidBox

/// Chi è assegnato a un to-do deve poterlo vedere: stessi casi di
/// `KBVisibilityScope.memberIdsIncludingAssignee` su Android e di
/// `reconcileAssignee` sul web.
final class KBVisibilityScopeTests: XCTestCase {

    func testMembersScopeAddsAssigneeOutsideTheList() {
        let ids = KBVisibilityScope.memberIdsIncludingAssignee(
            scope: KBVisibilityScope.members,
            memberIds: ["marco"],
            assignedTo: "luca",
            createdBy: "anna"
        )
        XCTAssertEqual(ids, ["luca", "marco"])
    }

    func testMembersScopeKeepsListWhenAssigneeIsInItOrIsTheCreator() {
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: KBVisibilityScope.members, memberIds: ["luca"], assignedTo: "luca", createdBy: "anna"),
            ["luca"]
        )
        // Il creatore vede sempre: non va aggiunto all'elenco.
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: KBVisibilityScope.members, memberIds: ["luca"], assignedTo: "anna", createdBy: "anna"),
            ["luca"]
        )
    }

    func testNoAssigneeOrOtherScopesLeaveTheListAlone() {
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: KBVisibilityScope.members, memberIds: ["luca"], assignedTo: nil, createdBy: "anna"),
            ["luca"]
        )
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: KBVisibilityScope.members, memberIds: ["luca"], assignedTo: "", createdBy: "anna"),
            ["luca"]
        )
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: KBVisibilityScope.family, memberIds: [], assignedTo: "luca", createdBy: "anna"),
            []
        )
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: KBVisibilityScope.onlyCreator, memberIds: [], assignedTo: "luca", createdBy: "anna"),
            []
        )
        // Campo assente: vale «famiglia», niente da aggiungere.
        XCTAssertEqual(
            KBVisibilityScope.memberIdsIncludingAssignee(
                scope: nil, memberIds: [], assignedTo: "luca", createdBy: "anna"),
            []
        )
    }
}
