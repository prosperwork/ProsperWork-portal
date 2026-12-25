"use client";

import { useCallback, useEffect, useState, type FormEvent } from "react";
import {
  Award,
  Check,
  Clock3,
  MapPin,
  Plus,
  RefreshCw,
  Search,
  ShieldCheck,
  Star,
  Trash2,
  Upload,
  Video,
  XCircle,
} from "lucide-react";
import { ConfirmModal } from "../_components/ConfirmModal";
import { PortalModal } from "../_components/PortalModal";
import { Empty, Pill, SectionTitle, niceDate } from "../_lib/portal-formatters";
import {
  ALLOWED_REVIEW_VIDEO_TYPES,
  MAX_REVIEW_VIDEO_BYTES,
  REVIEWER_ROLES,
  type ReviewStats,
  type ReviewStatus,
  type WebsiteReviewRecord,
} from "@/lib/academy/reviews";

const INSTRUMENTS = [
  "Piano & Keyboard",
  "Voice Training",
  "Saxophone",
  "Acoustic & Electric Guitar",
  "Violin",
  "Drums & Percussion",
  "Bass Guitar",
  "Music Theory & Exams",
];

type Counts = {
  all: number;
  pending: number;
  approved: number;
  rejected: number;
};

function getInitials(name: string) {
  const parts = name
    .trim()
    .replace(/^(mr|mrs|ms|miss|dr|prof|pastor|rev)\.?\s+/i, "")
    .split(/\s+/)
    .filter(Boolean);
  if (parts.length === 0) return "PW";
  if (parts.length === 1) return parts[0].slice(0, 2).toUpperCase();
  return `${parts[0][0]}${parts[parts.length - 1][0]}`.toUpperCase();
}

function StarRow({ rating, size = 15 }: { rating: number; size?: number }) {
  return (
    <span
      style={{ display: "inline-flex", alignItems: "center", gap: 2 }}
      aria-label={`${rating} out of 5 stars`}
    >
      {[1, 2, 3, 4, 5].map((n) => (
        <Star
          key={n}
          size={size}
          aria-hidden="true"
          style={{
            color: n <= rating ? "#d97706" : "#cbd5e1",
            fill: n <= rating ? "#d97706" : "none",
          }}
        />
      ))}
    </span>
  );
}

export default function WebsiteReviewsPage() {
  const [reviews, setReviews] = useState<WebsiteReviewRecord[]>([]);
  const [counts, setCounts] = useState<Counts>({
    all: 0,
    pending: 0,
    approved: 0,
    rejected: 0,
  });
  const [stats, setStats] = useState<ReviewStats>({
    averageRating: 0,
    totalCount: 0,
    distribution: { 1: 0, 2: 0, 3: 0, 4: 0, 5: 0 },
  });
  const [statusFilter, setStatusFilter] = useState<"all" | ReviewStatus>("all");
  const [search, setSearch] = useState("");
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<WebsiteReviewRecord | null>(
    null
  );
  const [deleteError, setDeleteError] = useState("");
  const [error, setError] = useState("");
  const [toast, setToast] = useState("");

  // Add review modal state
  const [createOpen, setCreateOpen] = useState(false);
  const [createBusy, setCreateBusy] = useState(false);
  const [createError, setCreateError] = useState("");
  const [newName, setNewName] = useState("");
  const [newRole, setNewRole] = useState<string>(REVIEWER_ROLES[0]);
  const [newInstrument, setNewInstrument] = useState("");
  const [newLocation, setNewLocation] = useState("");
  const [newRating, setNewRating] = useState(5);
  const [newTitle, setNewTitle] = useState("");
  const [newComment, setNewComment] = useState("");
  const [newVideoFile, setNewVideoFile] = useState<File | null>(null);
  const [newVideoPreview, setNewVideoPreview] = useState<string | null>(null);
  const [newFeatured, setNewFeatured] = useState(true);
  const [newVerified, setNewVerified] = useState(true);

  // Inline location editor state
  const [editingLocId, setEditingLocId] = useState<string | null>(null);
  const [editingLocValue, setEditingLocValue] = useState("");

  useEffect(() => {
    return () => {
      if (newVideoPreview) URL.revokeObjectURL(newVideoPreview);
    };
  }, [newVideoPreview]);

  const showToast = (msg: string) => {
    setToast(msg);
    setTimeout(() => {
      setToast((prev) => (prev === msg ? "" : prev));
    }, 3500);
  };

  const loadReviews = useCallback(
    async (silent = false) => {
      if (silent) setRefreshing(true);
      else setLoading(true);
      setError("");
      try {
        const params = new URLSearchParams();
        if (statusFilter !== "all") params.set("status", statusFilter);
        if (search.trim()) params.set("q", search.trim());
        const res = await fetch(`/api/reviews?${params.toString()}`, {
          credentials: "include",
          cache: "no-store",
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok) {
          throw new Error(data.error || "Could not load website reviews.");
        }
        setReviews(data.reviews || []);
        if (data.counts) setCounts(data.counts);
        if (data.stats) setStats(data.stats);
      } catch (err) {
        setError(
          err instanceof Error ? err.message : "Could not load website reviews."
        );
      } finally {
        setLoading(false);
        setRefreshing(false);
      }
    },
    [statusFilter, search]
  );

  useEffect(() => {
    const timer = setTimeout(() => {
      void loadReviews(false);
    }, 150);
    return () => clearTimeout(timer);
  }, [loadReviews]);

  const updateReview = async (
    id: string,
    patch: Record<string, unknown>,
    successMsg: string
  ) => {
    setBusyId(id);
    setError("");
    try {
      const res = await fetch("/api/reviews", {
        method: "PATCH",
        credentials: "include",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id, ...patch }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        throw new Error(data.error || "Failed to update review.");
      }
      showToast(successMsg);
      await loadReviews(true);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to update review.");
    } finally {
      setBusyId(null);
    }
  };

  const confirmDeleteReview = async () => {
    if (!deleteTarget) return;
    const review = deleteTarget;
    setBusyId(review.id);
    setDeleteError("");
    setError("");
    try {
      const res = await fetch(
        `/api/reviews?id=${encodeURIComponent(review.id)}`,
        {
          method: "DELETE",
          credentials: "include",
        }
      );
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        throw new Error(data.error || "Failed to delete review.");
      }
      setDeleteTarget(null);
      showToast("Review deleted.");
      await loadReviews(true);
    } catch (err) {
      setDeleteError(
        err instanceof Error ? err.message : "Failed to delete review."
      );
    } finally {
      setBusyId(null);
    }
  };

  const handleCreate = async (e: FormEvent) => {
    e.preventDefault();
    setCreateBusy(true);
    setCreateError("");
    try {
      let video_path: string | null = null;
      let video_mime_type: string | null = null;
      let video_size_bytes: number | null = null;

      if (newVideoFile) {
        const mime = newVideoFile.type || "video/mp4";
        if (
          !(ALLOWED_REVIEW_VIDEO_TYPES as readonly string[]).includes(mime)
        ) {
          throw new Error("Please upload an MP4, WebM, or MOV video file.");
        }
        if (newVideoFile.size > MAX_REVIEW_VIDEO_BYTES) {
          throw new Error("Video must be 50 MB or smaller.");
        }
        const urlRes = await fetch("/api/public/reviews/upload-url", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            contentType: mime,
            sizeBytes: newVideoFile.size,
          }),
        });
        const urlData = await urlRes.json().catch(() => ({}));
        if (!urlRes.ok || !urlData.signedUrl || !urlData.path) {
          throw new Error(urlData.error || "Could not prepare video upload.");
        }
        const putRes = await fetch(urlData.signedUrl, {
          method: "PUT",
          headers: { "Content-Type": mime },
          body: newVideoFile,
        });
        if (!putRes.ok) {
          throw new Error("Video upload failed. Please try again.");
        }
        video_path = urlData.path;
        video_mime_type = mime;
        video_size_bytes = newVideoFile.size;
      }

      const res = await fetch("/api/reviews", {
        method: "POST",
        credentials: "include",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          reviewer_name: newName,
          reviewer_role: newRole,
          instrument: newInstrument || null,
          location: newLocation || null,
          rating: newRating,
          title: newTitle || null,
          comment: newComment,
          video_path,
          video_mime_type,
          video_size_bytes,
          status: "approved",
          is_featured: newFeatured,
          is_verified: newVerified,
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        throw new Error(data.error || "Could not add review.");
      }
      setCreateOpen(false);
      setNewName("");
      setNewRole(REVIEWER_ROLES[0]);
      setNewInstrument("");
      setNewLocation("");
      setNewRating(5);
      setNewTitle("");
      setNewComment("");
      setNewVideoFile(null);
      if (newVideoPreview) {
        URL.revokeObjectURL(newVideoPreview);
        setNewVideoPreview(null);
      }
      setNewFeatured(true);
      setNewVerified(true);
      showToast("Review published to the website.");
      await loadReviews(true);
    } catch (err) {
      setCreateError(
        err instanceof Error ? err.message : "Could not add review."
      );
    } finally {
      setCreateBusy(false);
    }
  };

  return (
    <div style={{ display: "grid", gap: 20 }}>
      <SectionTitle
        title="Website Ratings & Reviews"
        detail="Moderate parent and student reviews submitted on prosperworkmusic.com before they go live."
        action={
          <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
            <button
              type="button"
              className="btn ghost"
              onClick={() => void loadReviews(true)}
              disabled={refreshing}
            >
              <RefreshCw size={15} aria-hidden="true" />
              {refreshing ? "Refreshing..." : "Refresh"}
            </button>
            <button
              type="button"
              className="btn primary"
              onClick={() => {
                setCreateError("");
                setCreateOpen(true);
              }}
            >
              <Plus size={15} aria-hidden="true" />
              Add Review
            </button>
          </div>
        }
      />

      {toast && (
        <div
          className="card"
          style={{
            padding: "12px 16px",
            borderColor: "#15803d",
            background: "rgba(21, 128, 61, 0.08)",
            color: "#166534",
            fontWeight: 500,
          }}
        >
          {toast}
        </div>
      )}

      {error && (
        <div
          className="card"
          style={{
            padding: "12px 16px",
            borderColor: "#b91c1c",
            background: "rgba(185, 28, 28, 0.08)",
            color: "#991b1b",
          }}
        >
          {error}
        </div>
      )}

      {/* Summary metrics */}
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(auto-fit, minmax(180px, 1fr))",
          gap: 12,
        }}
      >
        <div className="card" style={{ padding: 16 }}>
          <div style={{ fontSize: 12, color: "var(--muted)", marginBottom: 6 }}>
            Live Average Rating
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <strong style={{ fontSize: 24 }}>
              {stats.totalCount > 0 ? stats.averageRating.toFixed(1) : "—"}
            </strong>
            <StarRow rating={Math.round(stats.averageRating)} size={16} />
          </div>
        </div>

        <div className="card" style={{ padding: 16 }}>
          <div style={{ fontSize: 12, color: "var(--muted)", marginBottom: 6 }}>
            Pending Approval
          </div>
          <strong style={{ fontSize: 24, color: counts.pending > 0 ? "#b45309" : "inherit" }}>
            {counts.pending}
          </strong>
        </div>

        <div className="card" style={{ padding: 16 }}>
          <div style={{ fontSize: 12, color: "var(--muted)", marginBottom: 6 }}>
            Published on Website
          </div>
          <strong style={{ fontSize: 24, color: "#15803d" }}>
            {counts.approved}
          </strong>
        </div>

        <div className="card" style={{ padding: 16 }}>
          <div style={{ fontSize: 12, color: "var(--muted)", marginBottom: 6 }}>
            Rejected / Hidden
          </div>
          <strong style={{ fontSize: 24 }}>{counts.rejected}</strong>
        </div>
      </div>

      {/* Filter & Search toolbar */}
      <div
        className="card"
        style={{
          padding: 14,
          display: "flex",
          flexWrap: "wrap",
          gap: 12,
          alignItems: "center",
          justifyContent: "space-between",
        }}
      >
        <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
          {(
            [
              ["all", `All (${counts.all})`],
              ["pending", `Pending (${counts.pending})`],
              ["approved", `Approved (${counts.approved})`],
              ["rejected", `Rejected (${counts.rejected})`],
            ] as const
          ).map(([key, label]) => (
            <button
              key={key}
              type="button"
              className={statusFilter === key ? "btn primary" : "btn ghost"}
              onClick={() => setStatusFilter(key)}
            >
              {label}
            </button>
          ))}
        </div>

        <div
          style={{
            position: "relative",
            minWidth: 220,
            flex: "1 1 240px",
            maxWidth: 360,
          }}
        >
          <Search
            size={15}
            aria-hidden="true"
            style={{
              position: "absolute",
              left: 10,
              top: "50%",
              transform: "translateY(-50%)",
              color: "var(--muted)",
            }}
          />
          <input
            type="search"
            className="input"
            placeholder="Search reviewer, instrument, text..."
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            style={{ paddingLeft: 32, width: "100%" }}
          />
        </div>
      </div>

      {/* Reviews list */}
      {loading ? (
        <div className="card" style={{ padding: 32, textAlign: "center" }}>
          Loading reviews...
        </div>
      ) : reviews.length === 0 ? (
        <Empty
          title="No reviews found"
          detail={
            statusFilter === "pending"
              ? "There are no pending reviews awaiting moderation."
              : "Reviews submitted on the website or added by staff will appear here."
          }
        />
      ) : (
        <div style={{ display: "grid", gap: 12 }}>
          {reviews.map((review) => {
            const isBusy = busyId === review.id;
            return (
              <article
                key={review.id}
                className="card"
                style={{
                  padding: 18,
                  display: "grid",
                  gap: 12,
                  opacity: isBusy ? 0.65 : 1,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    flexWrap: "wrap",
                    justifyContent: "space-between",
                    alignItems: "flex-start",
                    gap: 12,
                  }}
                >
                  <div style={{ display: "flex", alignItems: "flex-start", gap: 12 }}>
                    <span
                      aria-hidden="true"
                      style={{
                        width: 40,
                        height: 40,
                        borderRadius: "999px",
                        flexShrink: 0,
                        display: "inline-flex",
                        alignItems: "center",
                        justifyContent: "center",
                        background: "linear-gradient(135deg, #1c7a5d 0%, #135b45 100%)",
                        color: "#ffffff",
                        fontSize: 13,
                        fontWeight: 700,
                        letterSpacing: "0.03em",
                      }}
                    >
                      {getInitials(review.reviewer_name)}
                    </span>
                    <div style={{ display: "grid", gap: 4 }}>
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          gap: 8,
                          flexWrap: "wrap",
                        }}
                      >
                        <strong style={{ fontSize: 16 }}>
                          {review.reviewer_name}
                        </strong>
                        <span style={{ fontSize: 13, color: "var(--muted)" }}>
                          {review.reviewer_role}
                          {review.instrument ? ` · ${review.instrument}` : ""}
                          {review.location ? ` · ${review.location}` : ""}
                        </span>
                      </div>
                      {editingLocId === review.id && (
                        <form
                          onSubmit={async (e) => {
                            e.preventDefault();
                            await updateReview(
                              review.id,
                              { location: editingLocValue.trim() || null },
                              "Review location updated."
                            );
                            setEditingLocId(null);
                          }}
                          style={{
                            display: "flex",
                            alignItems: "center",
                            gap: 6,
                            flexWrap: "wrap",
                            marginTop: 4,
                          }}
                        >
                          <input
                            type="text"
                            value={editingLocValue}
                            onChange={(e) => setEditingLocValue(e.target.value)}
                            placeholder="e.g. London, UK or Texas, USA"
                            maxLength={80}
                            style={{
                              padding: "4px 8px",
                              fontSize: 12,
                              borderRadius: 6,
                              border: "1px solid var(--line)",
                              minWidth: 190,
                            }}
                          />
                          <button
                            type="submit"
                            className="btn primary"
                            disabled={isBusy}
                            style={{ padding: "4px 10px", fontSize: 12 }}
                          >
                            Save
                          </button>
                          <button
                            type="button"
                            className="btn ghost"
                            onClick={() => setEditingLocId(null)}
                            style={{ padding: "4px 8px", fontSize: 12 }}
                          >
                            Cancel
                          </button>
                        </form>
                      )}
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          gap: 8,
                          flexWrap: "wrap",
                        }}
                      >
                        <StarRow rating={review.rating} />
                        <Pill
                          tone={
                            review.status === "approved"
                              ? "ok"
                              : review.status === "pending"
                              ? "warn"
                              : "danger"
                          }
                        >
                          {review.status}
                        </Pill>
                        {review.is_featured && (
                          <Pill tone="info">Featured on Home</Pill>
                        )}
                        {review.is_verified && (
                          <Pill tone="ok">Verified</Pill>
                        )}
                        {review.video_path && (
                          <Pill tone="info">Video</Pill>
                        )}
                        <span style={{ fontSize: 12, color: "var(--muted)" }}>
                          <Clock3
                            size={12}
                            aria-hidden="true"
                            style={{ verticalAlign: "-2px", marginRight: 4 }}
                          />
                          {niceDate(review.created_at)}
                        </span>
                      </div>
                    </div>
                  </div>

                  <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
                    {review.status !== "approved" && (
                      <button
                        type="button"
                        className="btn primary"
                        disabled={isBusy}
                        onClick={() =>
                          void updateReview(
                            review.id,
                            { status: "approved" },
                            "Review approved and published."
                          )
                        }
                      >
                        <Check size={14} aria-hidden="true" />
                        Approve
                      </button>
                    )}
                    {review.status !== "rejected" && (
                      <button
                        type="button"
                        className="btn ghost"
                        disabled={isBusy}
                        onClick={() =>
                          void updateReview(
                            review.id,
                            { status: "rejected", is_featured: false },
                            "Review hidden from website."
                          )
                        }
                      >
                        <XCircle size={14} aria-hidden="true" />
                        Reject
                      </button>
                    )}
                    {review.status === "approved" && (
                      <button
                        type="button"
                        className="btn ghost"
                        disabled={isBusy}
                        onClick={() =>
                          void updateReview(
                            review.id,
                            { is_featured: !review.is_featured },
                            review.is_featured
                              ? "Removed from Home highlights."
                              : "Marked as featured on Home."
                          )
                        }
                      >
                        <Award size={14} aria-hidden="true" />
                        {review.is_featured ? "Unfeature" : "Feature"}
                      </button>
                    )}
                    <button
                      type="button"
                      className="btn ghost"
                      disabled={isBusy}
                      onClick={() =>
                        void updateReview(
                          review.id,
                          { is_verified: !review.is_verified },
                          review.is_verified
                            ? "Verified badge removed."
                            : "Marked as verified family/student."
                        )
                      }
                    >
                      <ShieldCheck size={14} aria-hidden="true" />
                      {review.is_verified ? "Unverify" : "Verify"}
                    </button>
                    <button
                      type="button"
                      className="btn ghost"
                      disabled={isBusy}
                      onClick={() => {
                        if (editingLocId === review.id) {
                          setEditingLocId(null);
                        } else {
                          setEditingLocId(review.id);
                          setEditingLocValue(review.location || "");
                        }
                      }}
                    >
                      <MapPin size={14} aria-hidden="true" />
                      {review.location ? "Edit Location" : "Add Location"}
                    </button>
                    <button
                      type="button"
                      className="btn ghost"
                      disabled={isBusy}
                      aria-label={`Delete review by ${review.reviewer_name}`}
                      onClick={() => {
                        setDeleteError("");
                        setDeleteTarget(review);
                      }}
                      style={{ color: "#b91c1c" }}
                    >
                      <Trash2 size={14} aria-hidden="true" />
                    </button>
                  </div>
                </div>

                {review.title && (
                  <div style={{ fontWeight: 600, fontSize: 15 }}>
                    {review.title}
                  </div>
                )}

                {review.video_url && (
                  <div
                    style={{
                      maxWidth: 480,
                      borderRadius: 12,
                      overflow: "hidden",
                      border: "1px solid var(--border)",
                      background: "#0a2e22",
                    }}
                  >
                    <video
                      src={review.video_url}
                      controls
                      playsInline
                      preload="metadata"
                      style={{
                        width: "100%",
                        maxHeight: 300,
                        display: "block",
                      }}
                    />
                  </div>
                )}

                {review.comment && (
                  <p
                    style={{
                      margin: 0,
                      lineHeight: 1.6,
                      whiteSpace: "pre-wrap",
                    }}
                  >
                    {review.comment}
                  </p>
                )}
              </article>
            );
          })}
        </div>
      )}

      {/* Add review modal */}
      <PortalModal
        open={createOpen}
        busy={createBusy}
        title="Add Verified Website Review"
        onClose={() => !createBusy && setCreateOpen(false)}
      >
          <form onSubmit={handleCreate} style={{ display: "grid", gap: 14 }}>
            {createError && (
              <div
                style={{
                  padding: "10px 12px",
                  borderRadius: 8,
                  background: "rgba(185, 28, 28, 0.08)",
                  color: "#991b1b",
                  fontSize: 13,
                }}
              >
                {createError}
              </div>
            )}

            <div style={{ display: "grid", gap: 6 }}>
              <label style={{ fontSize: 13, fontWeight: 600 }}>Rating</label>
              <div style={{ display: "flex", gap: 6 }}>
                {[1, 2, 3, 4, 5].map((n) => (
                  <button
                    key={n}
                    type="button"
                    onClick={() => setNewRating(n)}
                    aria-label={`${n} stars`}
                    style={{
                      background: "transparent",
                      border: "1px solid var(--border)",
                      borderRadius: 8,
                      padding: "6px 10px",
                      cursor: "pointer",
                      display: "inline-flex",
                      alignItems: "center",
                      gap: 4,
                    }}
                  >
                    <Star
                      size={16}
                      style={{
                        color: n <= newRating ? "#d97706" : "#94a3b8",
                        fill: n <= newRating ? "#d97706" : "none",
                      }}
                    />
                    <span>{n}</span>
                  </button>
                ))}
              </div>
            </div>

            <div
              style={{
                display: "grid",
                gridTemplateColumns: "1fr 1fr",
                gap: 10,
              }}
            >
              <label style={{ display: "grid", gap: 4, fontSize: 13 }}>
                <span>Reviewer Name *</span>
                <input
                  className="input"
                  required
                  minLength={2}
                  maxLength={80}
                  value={newName}
                  onChange={(e) => setNewName(e.target.value)}
                  placeholder="e.g. Mrs. Adeola O."
                />
              </label>

              <label style={{ display: "grid", gap: 4, fontSize: 13 }}>
                <span>Role *</span>
                <select
                  className="input"
                  value={newRole}
                  onChange={(e) => setNewRole(e.target.value)}
                >
                  {REVIEWER_ROLES.map((role) => (
                    <option key={role} value={role}>
                      {role}
                    </option>
                  ))}
                </select>
              </label>
            </div>

            <div
              style={{
                display: "grid",
                gridTemplateColumns: "1fr 1fr",
                gap: 10,
              }}
            >
              <label style={{ display: "grid", gap: 4, fontSize: 13 }}>
                <span>Instrument / Course</span>
                <select
                  className="input"
                  value={newInstrument}
                  onChange={(e) => setNewInstrument(e.target.value)}
                >
                  <option value="">General / All Courses</option>
                  {INSTRUMENTS.map((inst) => (
                    <option key={inst} value={inst}>
                      {inst}
                    </option>
                  ))}
                </select>
              </label>

              <label style={{ display: "grid", gap: 4, fontSize: 13 }}>
                <span>Location (optional)</span>
                <input
                  className="input"
                  maxLength={80}
                  value={newLocation}
                  onChange={(e) => setNewLocation(e.target.value)}
                  placeholder="e.g. Lagos, Nigeria or London, UK"
                />
              </label>
            </div>

            <label style={{ display: "grid", gap: 4, fontSize: 13 }}>
              <span>Headline (optional)</span>
              <input
                className="input"
                maxLength={120}
                value={newTitle}
                onChange={(e) => setNewTitle(e.target.value)}
                placeholder="e.g. Patient teachers and steady progress"
              />
            </label>

            <label style={{ display: "grid", gap: 4, fontSize: 13 }}>
              <span>Review {newVideoFile ? "(optional with video)" : "*"}</span>
              <textarea
                className="input"
                required={!newVideoFile}
                rows={4}
                minLength={newVideoFile ? 0 : 10}
                maxLength={1200}
                value={newComment}
                onChange={(e) => setNewComment(e.target.value)}
                placeholder="Write the parent or student's review..."
              />
            </label>

            <div style={{ display: "grid", gap: 6, fontSize: 13 }}>
              <span>Video review (optional, MP4/WebM/MOV, max 50 MB)</span>
              <label
                className="btn ghost"
                style={{
                  justifyContent: "center",
                  cursor: "pointer",
                  borderStyle: "dashed",
                }}
              >
                <Upload size={14} aria-hidden="true" />
                {newVideoFile
                  ? `${newVideoFile.name} (${(
                      newVideoFile.size /
                      (1024 * 1024)
                    ).toFixed(1)} MB)`
                  : "Choose video file"}
                <input
                  type="file"
                  accept="video/mp4,video/webm,video/quicktime"
                  style={{ display: "none" }}
                  onChange={(e) => {
                    const file = e.target.files?.[0] || null;
                    if (newVideoPreview) URL.revokeObjectURL(newVideoPreview);
                    setNewVideoFile(file);
                    setNewVideoPreview(file ? URL.createObjectURL(file) : null);
                  }}
                />
              </label>
              {newVideoPreview && (
                <div style={{ display: "grid", gap: 6 }}>
                  <video
                    src={newVideoPreview}
                    controls
                    playsInline
                    style={{
                      width: "100%",
                      maxHeight: 200,
                      borderRadius: 10,
                      background: "#0a2e22",
                    }}
                  />
                  <button
                    type="button"
                    className="btn ghost"
                    onClick={() => {
                      if (newVideoPreview) URL.revokeObjectURL(newVideoPreview);
                      setNewVideoFile(null);
                      setNewVideoPreview(null);
                    }}
                  >
                    <Video size={14} aria-hidden="true" />
                    Remove video
                  </button>
                </div>
              )}
            </div>

            <div style={{ display: "flex", gap: 16, flexWrap: "wrap" }}>
              <label
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 13,
                }}
              >
                <input
                  type="checkbox"
                  checked={newFeatured}
                  onChange={(e) => setNewFeatured(e.target.checked)}
                />
                Feature on Home page
              </label>
              <label
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 13,
                }}
              >
                <input
                  type="checkbox"
                  checked={newVerified}
                  onChange={(e) => setNewVerified(e.target.checked)}
                />
                Show Verified badge
              </label>
            </div>

            <div
              style={{
                display: "flex",
                justifyContent: "flex-end",
                gap: 8,
                marginTop: 4,
              }}
            >
              <button
                type="button"
                className="btn ghost"
                disabled={createBusy}
                onClick={() => setCreateOpen(false)}
              >
                Cancel
              </button>
              <button
                type="submit"
                className="btn primary"
                disabled={createBusy}
              >
                {createBusy ? "Publishing..." : "Publish Review"}
              </button>
            </div>
        </form>
      </PortalModal>

      <ConfirmModal
        isOpen={Boolean(deleteTarget)}
        title="Delete Website Review"
        message={
          deleteTarget
            ? `Permanently delete the review by ${deleteTarget.reviewer_name}? This cannot be undone.`
            : ""
        }
        confirmLabel="Delete Review"
        cancelLabel="Cancel"
        tone="danger"
        busy={Boolean(deleteTarget && busyId === deleteTarget.id)}
        error={deleteError}
        onConfirm={confirmDeleteReview}
        onCancel={() => {
          if (deleteTarget && busyId === deleteTarget.id) return;
          setDeleteTarget(null);
          setDeleteError("");
        }}
      />
    </div>
  );
}
