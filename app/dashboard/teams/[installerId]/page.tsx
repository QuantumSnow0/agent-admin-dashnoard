import { notFound } from "next/navigation";
import { requireDashboardAdmin } from "@/lib/utils/admin";
import { fetchAdminTeamDetail } from "@/lib/admin-teams";
import { TeamDetail } from "@/components/teams/team-detail";

export const dynamic = "force-dynamic";
export const revalidate = 0;

type PageProps = {
  params: Promise<{ installerId: string }>;
};

export default async function TeamDetailPage({ params }: PageProps) {
  const { supabase } = await requireDashboardAdmin();
  const { installerId } = await params;
  const { installer, members, invitations, error } = await fetchAdminTeamDetail(
    supabase,
    installerId,
  );

  if (!installer) {
    notFound();
  }

  return (
    <div className="space-y-6 -ml-2 -mt-6">
      <TeamDetail
        installer={installer}
        members={members}
        invitations={invitations}
        loadError={error}
      />
    </div>
  );
}
