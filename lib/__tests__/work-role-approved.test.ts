import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  shouldSendWorkRoleApprovalNotification,
  workRoleApprovedCopy,
  workRoleApprovedCopyReason,
} from "../notifications/work-role-approved";

describe("work role approval notifications", () => {
  it("sends after first Agent and Installer approval", () => {
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "approve",
        alreadyConfirmed: false,
        previousIsInstaller: true,
        nextIsInstaller: false,
      }),
      true,
    );
    assert.equal(
      workRoleApprovedCopy({ isInstaller: false, reason: "first" }).title,
      "Your Agent role has been approved!",
    );
    assert.equal(
      workRoleApprovedCopy({ isInstaller: false, reason: "first" }).message,
      "Your WAM Apps account is ready. You can now access your Agent features.",
    );
    assert.equal(
      workRoleApprovedCopy({ isInstaller: true, reason: "first" }).title,
      "Your Installer role has been approved!",
    );
    assert.equal(
      workRoleApprovedCopy({ isInstaller: true, reason: "first" }).message,
      "Your WAM Apps account is ready. You can now access your Installer features.",
    );
  });

  it("sends for role-change approval and direct assignment", () => {
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "approve_role_change",
        alreadyConfirmed: true,
        previousIsInstaller: true,
        nextIsInstaller: false,
      }),
      true,
    );
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "change_role",
        alreadyConfirmed: false,
        previousIsInstaller: true,
        nextIsInstaller: false,
      }),
      true,
    );
    assert.equal(
      workRoleApprovedCopyReason({
        action: "approve_role_change",
        alreadyConfirmed: true,
      }),
      "change",
    );
    assert.match(
      workRoleApprovedCopy({ isInstaller: false, reason: "change" }).title,
      /new Agent role has been approved/,
    );
  });

  it("does not send for reject or a repeated same-role approval", () => {
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "reject",
        alreadyConfirmed: false,
        previousIsInstaller: null,
        nextIsInstaller: true,
      }),
      false,
    );
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "reject_role_change",
        alreadyConfirmed: true,
        previousIsInstaller: true,
        nextIsInstaller: false,
      }),
      false,
    );
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "approve",
        alreadyConfirmed: true,
        previousIsInstaller: true,
        nextIsInstaller: true,
      }),
      false,
    );
    assert.equal(
      shouldSendWorkRoleApprovalNotification({
        action: "change_role",
        alreadyConfirmed: true,
        previousIsInstaller: false,
        nextIsInstaller: false,
      }),
      false,
    );
  });
});
