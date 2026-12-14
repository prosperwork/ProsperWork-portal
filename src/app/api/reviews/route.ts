import { NextResponse } from "next/server";
import { identity } from "@/lib/supabase/identity";
import {
  impersonationBlocked,
  provisioningClient,
  sameOrigin,
} from "@/lib/supabase/server";
import {
  REVIEW_MANAGER_ROLES,
  REVIEW_VIDEO_BUCKET,
  adminCreateReviewSchema,
  adminPatchReviewSchema,
  computeReviewStats,
  type WebsiteReviewRecord,
} from "@/lib/academy/reviews";

export const dynamic = "force-dynamic";

const reply = (body: object, status = 200) =>
  NextResponse.json(body, {
    status,
    headers: { "Cache-Control": "private, no-store" },
  });

async function requireReviewerSession() {
  const { profile } = await identity();
  if (!profile || profile.status !== "active") {
    return {
      profile: null,
      denied: reply({ error: "Active academy session required." }, 403),
    };
  }
  const hasRole =
    REVIEW_MANAGER_ROLES.has(profile.role) ||
    Boolean(profile.permissions?.includes("workspace.reviews"));
  if (!hasRole) {
    return {
      profile: null,
      denied: reply(
        { error: "You do not have permission to manage website reviews." },
        403
      ),
    };
  }
  return { profile, denied: null };
}

export async function GET(request: Request) {
  try {
    const { denied } = await requireReviewerSession();
    if (denied) return denied;

    const { searchParams } = new URL(request.url);
    const statusFilter = searchParams.get("status") || "all";
    const q = searchParams.get("q")?.trim().toLowerCase() || "";

    const admin = provisioningClient();
    const { data, error } = await admin
      .from("pw_website_reviews")
      .select("*")
      .order("created_at", { ascending: false });

    if (error) {
      console.error("Failed to load website reviews:", error);
      return reply({ error: "Reviews could not be loaded." }, 500);
    }

    const allReviews = (data || []) as WebsiteReviewRecord[];
    const counts = {
      all: allReviews.length,
      pending: allReviews.filter((r) => r.status === "pending").length,
      approved: allReviews.filter((r) => r.status === "approved").length,
      rejected: allReviews.filter((r) => r.status === "rejected").length,
    };

    const stats = computeReviewStats(
      allReviews.filter((r) => r.status === "approved")
    );

    let filtered = allReviews;
    if (statusFilter !== "all") {
      filtered = filtered.filter((r) => r.status === statusFilter);
    }
    if (q) {
      filtered = filtered.filter(
        (r) =>
          r.reviewer_name.toLowerCase().includes(q) ||
          r.comment.toLowerCase().includes(q) ||
          (r.title && r.title.toLowerCase().includes(q)) ||
          (r.instrument && r.instrument.toLowerCase().includes(q)) ||
          (r.location && r.location.toLowerCase().includes(q))
      );
    }

    // Batch-sign video URLs so staff can preview videos before approving
    const videoPaths = filtered
      .map((r) => r.video_path)
      .filter((p): p is string => Boolean(p));

    if (videoPaths.length > 0) {
      const signedRes = await admin.storage
        .from(REVIEW_VIDEO_BUCKET)
        .createSignedUrls(videoPaths, 3600);
      if (signedRes.data) {
        const urlMap = new Map<string, string>();
        for (const item of signedRes.data) {
          if (item.path && item.signedUrl) {
            urlMap.set(item.path, item.signedUrl);
          }
        }
        filtered = filtered.map((r) => ({
          ...r,
          video_url: r.video_path ? urlMap.get(r.video_path) ?? null : null,
        }));
      }
    }

    return reply({ reviews: filtered, counts, stats });
  } catch (err) {
    console.error("GET /api/reviews error:", err);
    return reply({ error: "Reviews could not be loaded." }, 500);
  }
}

export async function POST(request: Request) {
  try {
    if (!sameOrigin(request)) {
      return reply({ error: "Invalid request origin." }, 403);
    }
    const { profile, denied } = await requireReviewerSession();
    if (denied || !profile) return denied!;
    const blocked = impersonationBlocked(profile);
    if (blocked) return blocked;

    const rawBody = await request.json().catch(() => null);
    const parsed = adminCreateReviewSchema.safeParse(rawBody);
    if (!parsed.success) {
      return reply(
        {
          error:
            parsed.error.issues[0]?.message ||
            "Please check the review fields.",
        },
        400
      );
    }

    const data = parsed.data;
    const admin = provisioningClient();
    const { data: created, error } = await admin
      .from("pw_website_reviews")
      .insert({
        reviewer_name: data.reviewer_name,
        reviewer_role: data.reviewer_role,
        instrument: data.instrument,
        location: data.location,
        rating: data.rating,
        title: data.title,
        comment: data.comment,
        video_path: data.video_path,
        video_mime_type: data.video_mime_type,
        video_size_bytes: data.video_size_bytes,
        status: data.status,
        is_featured: data.is_featured,
        is_verified: data.is_verified,
        source: "admin",
        submitted_by_user_id: profile.id,
        reviewed_by: data.status === "pending" ? null : profile.id,
        reviewed_at:
          data.status === "pending" ? null : new Date().toISOString(),
      })
      .select("*")
      .single();

    if (error) {
      console.error("Failed to create review:", error);
      return reply({ error: "Could not create review." }, 500);
    }

    return reply({ review: created }, 201);
  } catch (err) {
    console.error("POST /api/reviews error:", err);
    return reply({ error: "Could not create review." }, 500);
  }
}

export async function PATCH(request: Request) {
  try {
    if (!sameOrigin(request)) {
      return reply({ error: "Invalid request origin." }, 403);
    }
    const { profile, denied } = await requireReviewerSession();
    if (denied || !profile) return denied!;
    const blocked = impersonationBlocked(profile);
    if (blocked) return blocked;

    const rawBody = await request.json().catch(() => null);
    const parsed = adminPatchReviewSchema.safeParse(rawBody);
    if (!parsed.success) {
      return reply(
        {
          error:
            parsed.error.issues[0]?.message ||
            "Invalid review update payload.",
        },
        400
      );
    }

    const { id, ...updates } = parsed.data;
    const payload: Record<string, unknown> = { ...updates };
    if (updates.status !== undefined) {
      payload.reviewed_by = profile.id;
      payload.reviewed_at = new Date().toISOString();
    }

    const admin = provisioningClient();
    const { data: updated, error } = await admin
      .from("pw_website_reviews")
      .update(payload)
      .eq("id", id)
      .select("*")
      .single();

    if (error) {
      console.error("Failed to update review:", error);
      return reply({ error: "Could not update review." }, 500);
    }

    return reply({ review: updated });
  } catch (err) {
    console.error("PATCH /api/reviews error:", err);
    return reply({ error: "Could not update review." }, 500);
  }
}

export async function DELETE(request: Request) {
  try {
    if (!sameOrigin(request)) {
      return reply({ error: "Invalid request origin." }, 403);
    }
    const { profile, denied } = await requireReviewerSession();
    if (denied || !profile) return denied!;
    const blocked = impersonationBlocked(profile);
    if (blocked) return blocked;

    const { searchParams } = new URL(request.url);
    const id = searchParams.get("id");
    if (!id || !/^[0-9a-f-]{36}$/i.test(id)) {
      return reply({ error: "Valid review ID required." }, 400);
    }

    const admin = provisioningClient();
    const existing = await admin
      .from("pw_website_reviews")
      .select("video_path")
      .eq("id", id)
      .maybeSingle();

    const { error } = await admin
      .from("pw_website_reviews")
      .delete()
      .eq("id", id);

    if (error) {
      console.error("Failed to delete review:", error);
      return reply({ error: "Could not delete review." }, 500);
    }

    // Best-effort storage cleanup if a video was attached
    const videoPath = existing.data?.video_path;
    if (videoPath) {
      await admin.storage
        .from(REVIEW_VIDEO_BUCKET)
        .remove([videoPath])
        .catch(() => undefined);
    }

    return reply({ ok: true, id });
  } catch (err) {
    console.error("DELETE /api/reviews error:", err);
    return reply({ error: "Could not delete review." }, 500);
  }
}
