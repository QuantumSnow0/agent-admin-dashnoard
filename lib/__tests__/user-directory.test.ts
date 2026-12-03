import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { buildAgentReviewPatch } from "../agent-review";
import {
  directoryRoleDisplay,
  isApprovedAgentCountRow,
  isApprovedInstallerCountRow,
  isAwaitingRoleApproval,
  isAwaitingRoleSelection,
  isPrivilegedWorkRoleAccount,
  summarizeWorkRoleCounts,
} from "../user-directory";

const adminId = "admin-1";

function apply(
  row: Parameters<typeof buildAgentReviewPatch>[0],
  action: Parameters<typeof buildAgentReviewPatch>[1],
  isInstaller?: boolean,
) {
  const result = buildAgentReviewPatch(row, action, isInstaller, {
    confirmedBy: adminId,
  });
  if (!("patch" in result)) throw new Error(result.error);
  return { ...row, ...result.patch } as typeof row & Record<string, unknown>;
}

describe("role confirmation statistics", () => {
  it("scenarios 1-5: user selections await Admin and do not count as approved", () => {
    const histInstallerSelectsInstaller = {
      status: "approved",
      is_installer: true,
      requested_is_installer: true,
      pending_role_change_is_installer: true,
      work_role_confirmed_at: null,
    };
    const histInstallerSelectsAgent = {
      status: "approved",
      is_installer: true,
      requested_is_installer: false,
      pending_role_change_is_installer: false,
      work_role_confirmed_at: null,
    };
    const histAgentSelectsAgent = {
      status: "approved",
      is_installer: false,
      requested_is_installer: false,
      pending_role_change_is_installer: false,
      work_role_confirmed_at: null,
    };
    const newInstaller = {
      status: "pending",
      is_installer: false,
      requested_is_installer: true,
      pending_role_change_is_installer: true,
      work_role_confirmed_at: null,
    };
    const newAgent = {
      status: "pending",
      is_installer: false,
      requested_is_installer: false,
      pending_role_change_is_installer: false,
      work_role_confirmed_at: null,
    };

    for (const row of [
      histInstallerSelectsInstaller,
      histInstallerSelectsAgent,
      histAgentSelectsAgent,
      newInstaller,
      newAgent,
    ]) {
      assert.equal(isApprovedInstallerCountRow(row), false);
      assert.equal(isApprovedAgentCountRow(row), false);
      assert.equal(isAwaitingRoleApproval(row), true);
      assert.equal(directoryRoleDisplay(row).primary, "Awaiting Role Approval");
    }
    assert.notEqual(
      directoryRoleDisplay(histInstallerSelectsInstaller).primary,
      "Installer — Approved",
    );
  });

  it("scenario 6-7: Admin approval of a request increases official counts", () => {
    const pendingInstaller = {
      status: "pending",
      is_installer: false,
      requested_is_installer: true,
      pending_role_change_is_installer: true,
      work_role_confirmed_at: null,
    };
    const approvedInstaller = apply(pendingInstaller, "approve", true);
    assert.equal(isApprovedInstallerCountRow(approvedInstaller), true);
    assert.equal(approvedInstaller.work_role_confirmation_source, "admin_approved");
    assert.equal(approvedInstaller.work_role_confirmed_by, adminId);

    const pendingAgent = {
      status: "approved",
      is_installer: true,
      requested_is_installer: false,
      pending_role_change_is_installer: false,
      work_role_confirmed_at: null,
    };
    const approvedAgent = apply(pendingAgent, "approve_role_change", false);
    assert.equal(isApprovedAgentCountRow(approvedAgent), true);
    assert.equal(approvedAgent.is_installer, false);
  });

  it("scenario 8-9: Admin assignment is immediate and official", () => {
    const historical = {
      status: "approved",
      is_installer: true,
      requested_is_installer: null,
      pending_role_change_is_installer: null,
      work_role_confirmed_at: null,
    };
    assert.equal(isAwaitingRoleSelection(historical), true);
    const assignedInstaller = apply(historical, "change_role", true);
    assert.equal(isApprovedInstallerCountRow(assignedInstaller), true);
    assert.equal(assignedInstaller.work_role_confirmation_source, "admin_assigned");
    assert.ok(assignedInstaller.work_role_onboarding_at);
    assert.equal(assignedInstaller.pending_role_change_is_installer, null);

    const assignedAgent = apply(historical, "change_role", false);
    assert.equal(isApprovedAgentCountRow(assignedAgent), true);
  });

  it("scenario 10: pending role change keeps the current approved role", () => {
    const confirmed = {
      status: "approved",
      is_installer: true,
      requested_is_installer: false,
      pending_role_change_is_installer: false,
      work_role_confirmed_at: "2026-12-02T12:00:00.000Z",
    };
    assert.equal(isApprovedInstallerCountRow(confirmed), true);
    assert.equal(isApprovedAgentCountRow(confirmed), false);
    assert.equal(isAwaitingRoleApproval(confirmed), true);
    const display = directoryRoleDisplay(confirmed);
    assert.equal(display.primary, "Installer — Approved");
    assert.equal(display.secondary, "Requested: Agent");
  });

  it("scenario 11: rejecting a request does not change approved-role counts", () => {
    const confirmed = {
      status: "approved",
      is_installer: true,
      requested_is_installer: false,
      pending_role_change_is_installer: false,
      work_role_confirmed_at: "2026-12-02T12:00:00.000Z",
      work_role_onboarding_at: "2026-12-01T12:00:00.000Z",
    };
    const rejected = apply(confirmed, "reject_role_change");
    assert.equal(isApprovedInstallerCountRow(rejected), true);
    assert.equal(rejected.is_installer, true);
    assert.equal(rejected.pending_role_change_is_installer, null);
    assert.equal(rejected.work_role_confirmed_at, confirmed.work_role_confirmed_at);
  });

  it("scenario 12: Admin and Super Admin are excluded from onboarding stats", () => {
    const admin = {
      status: "approved",
      is_installer: true,
      is_admin: true,
      requested_is_installer: null,
      pending_role_change_is_installer: null,
      work_role_confirmed_at: null,
    };
    const superAdmin = {
      ...admin,
      is_admin: false,
      is_super_admin: true,
    };
    assert.equal(isPrivilegedWorkRoleAccount(admin), true);
    assert.equal(isAwaitingRoleSelection(admin), false);
    assert.equal(isApprovedInstallerCountRow(admin), false);
    assert.equal(isAwaitingRoleSelection(superAdmin), false);
    assert.equal(directoryRoleDisplay(admin).primary, "Admin");
  });

  it("summarizes the four role statistics without using historical is_installer alone", () => {
    const counts = summarizeWorkRoleCounts([
      {
        status: "approved",
        is_installer: true,
        work_role_confirmed_at: null,
      },
      {
        status: "approved",
        is_installer: true,
        work_role_confirmed_at: "2026-12-02T00:00:00.000Z",
      },
      {
        status: "approved",
        is_installer: false,
        work_role_confirmed_at: "2026-12-02T00:00:00.000Z",
      },
      {
        status: "pending",
        is_installer: false,
        requested_is_installer: true,
        pending_role_change_is_installer: true,
        work_role_confirmed_at: null,
      },
    ]);
    assert.deepEqual(counts, {
      installers: 1,
      agents: 1,
      awaitingSelection: 1,
      awaitingApproval: 1,
    });
  });
});
