import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  buildAgentReviewPatch,
  isMissingColumnError,
  withoutWorkRoleColumns,
} from "../agent-review";

const approvedInstaller = {
  status: "approved",
  is_installer: true,
  requested_is_installer: true,
  pending_role_change_is_installer: false,
};

const pendingAgentRequest = {
  status: "pending",
  is_installer: true,
  requested_is_installer: false,
  pending_role_change_is_installer: null,
};

describe("buildAgentReviewPatch", () => {
  it("approves a new registration with an explicit corrected role", () => {
    const result = buildAgentReviewPatch(pendingAgentRequest, "approve", true);
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    assert.equal(result.patch.status, "approved");
    assert.equal(result.patch.is_installer, true);
    assert.equal(result.patch.lead_dispatch_scope, "none");
  });

  it("approves using requested role when no override is given", () => {
    const result = buildAgentReviewPatch(pendingAgentRequest, "approve");
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    assert.equal(result.patch.is_installer, false);
  });

  it("corrects requested role without changing approved role or status", () => {
    const result = buildAgentReviewPatch(
      pendingAgentRequest,
      "correct_requested_role",
      true,
    );
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    assert.equal(result.patch.requested_is_installer, true);
    assert.equal(result.patch.pending_role_change_is_installer, true);
    assert.equal(result.patch.is_installer, undefined);
    assert.equal(result.patch.status, undefined);
  });

  it("approves a role change from pending_role_change_is_installer", () => {
    const result = buildAgentReviewPatch(
      approvedInstaller,
      "approve_role_change",
    );
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    assert.equal(result.patch.is_installer, false);
    assert.equal(result.patch.pending_role_change_is_installer, null);
    assert.equal(result.patch.status, undefined);
  });

  it("rejects a role change without touching is_installer", () => {
    const result = buildAgentReviewPatch(
      approvedInstaller,
      "reject_role_change",
    );
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    assert.equal(result.patch.is_installer, undefined);
    assert.equal(result.patch.pending_role_change_is_installer, null);
  });

  it("strips pending work-role columns when the schema is not applied yet", () => {
    const result = buildAgentReviewPatch(pendingAgentRequest, "approve", false);
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    const slim = withoutWorkRoleColumns(result.patch);
    assert.equal(slim.is_installer, false);
    assert.equal(slim.status, "approved");
    assert.equal(slim.requested_is_installer, undefined);
    assert.equal(slim.pending_role_change_is_installer, undefined);
    assert.equal(
      isMissingColumnError("column agents.requested_is_installer does not exist"),
      true,
    );
  });

  it("admin change_role sets approved role immediately", () => {
    const result = buildAgentReviewPatch(
      approvedInstaller,
      "change_role",
      false,
      { confirmedBy: "admin-1" },
    );
    assert.equal("patch" in result, true);
    if (!("patch" in result)) return;
    assert.equal(result.patch.is_installer, false);
    assert.equal(result.patch.pending_role_change_is_installer, null);
    assert.equal(result.patch.work_role_confirmation_source, "admin_assigned");
    assert.equal(result.patch.work_role_confirmed_by, "admin-1");
    assert.ok(result.patch.work_role_confirmed_at);
    assert.ok(result.patch.work_role_onboarding_at);
  });
});
