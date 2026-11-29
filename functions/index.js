const functions = require("firebase-functions");
const admin = require("firebase-admin");
const { FieldValue } = require("firebase-admin/firestore");

admin.initializeApp();

exports.sendNotificationToAllUsers = functions.https.onRequest(async (req, res) => {
  if (req.method !== "POST") {
    return res.status(405).json({ error: "Method not allowed." });
  }

  const authorization = req.get("Authorization") || "";
  const match = authorization.match(/^Bearer (.+)$/i);
  if (!match) {
    return res.status(401).json({ error: "Authentication is required." });
  }

  let caller;
  try {
    caller = await admin.auth().verifyIdToken(match[1]);
  } catch (error) {
    return res.status(401).json({ error: "Invalid authentication token." });
  }

  const isSuperAdmin = caller.medlifeSuperAdmin === true;
  const isAuthorizedStaff = caller.medlifeRole === "staff"
    && caller.medlifeStaffActive === true
    && Array.isArray(caller.medlifePermissions)
    && caller.medlifePermissions.includes("notifications.manage");

  if (!isSuperAdmin && !isAuthorizedStaff) {
    return res.status(403).json({ error: "You are not allowed to send notifications." });
  }

  try {
    const snapshot = await admin.firestore().collection("users").get();
    const tokens = [];

    snapshot.forEach((doc) => {
      const data = doc.data();
      if (typeof data.fcmToken === "string" && data.fcmToken.trim()) {
        tokens.push(data.fcmToken.trim());
      }
    });

    if (tokens.length === 0) {
      return res.status(200).json({ sent: 0, message: "No tokens found." });
    }

    const result = await admin.messaging().sendEachForMulticast({
      tokens,
      notification: {
        title: "MedLife",
        body: "You have a new notification from MedLife.",
      },
    });

    await recordMedLifeActivity({
      actorUid: caller.uid,
      action: "notifications.broadcast_sent",
      details: {
        sent: result.successCount,
        failed: result.failureCount,
      },
    });

    return res.status(200).json({
      sent: result.successCount,
      failed: result.failureCount,
    });
  } catch (error) {
    console.error("sendNotificationToAllUsers failed:", error);
    return res.status(500).json({ error: "Unable to send notifications." });
  }
});

// ============================================================
// MedLife Super Admin bootstrap
// Only the explicitly configured account can grant itself the
// initial Super Admin custom claim. This does not change Firestore
// rules or existing user documents.
// ============================================================

const { onCall, HttpsError } = require("firebase-functions/v2/https");

const MEDLIFE_SUPER_ADMIN_UID = "DmoPC05QspbB8QVKwir5Y0Zggcz1";

// Audit events are written only by trusted Cloud Functions using Admin SDK.
async function recordMedLifeActivity({ actorUid, action, targetUid = "", details = {} }) {
  try {
    await admin.firestore().collection("activityLogs").add({
      actorUid,
      action,
      targetUid,
      details,
      createdAt: FieldValue.serverTimestamp(),
    });
  } catch (error) {
    // Audit logging failures must be visible to operators without undoing
    // an already completed administrative action.
    console.error("recordMedLifeActivity failed:", error);
  }
}

exports.bootstrapMedLifeSuperAdmin = onCall(async (request) => {
  // This bootstrap identity is an Auth Emulator fixture, not a production
  // administrator. Production Super Admin provisioning must use a trusted
  // one-time Admin SDK procedure and must never be self-service.
  if (process.env.FUNCTIONS_EMULATOR !== "true") {
    throw new HttpsError(
      "failed-precondition",
      "Super Admin bootstrap is disabled outside the Firebase Emulator."
    );
  }

  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in before bootstrapping the admin account.");
  }

  if (request.auth.uid !== MEDLIFE_SUPER_ADMIN_UID) {
    throw new HttpsError("permission-denied", "This account is not authorized to bootstrap MedLife Super Admin.");
  }

  const user = await admin.auth().getUser(MEDLIFE_SUPER_ADMIN_UID);
  const existingClaims = user.customClaims || {};

  await admin.auth().setCustomUserClaims(MEDLIFE_SUPER_ADMIN_UID, {
    ...existingClaims,
    medlifeSuperAdmin: true,
    medlifeRole: "super_admin",
  });

  return {
    success: true,
    message: "MedLife Super Admin claim assigned.",
    uid: MEDLIFE_SUPER_ADMIN_UID,
  };
});

// ============================================================
// Secure staff directory (Super Admin only)
// Uses Firebase Admin SDK so the dashboard does not need broad
// client-side permission to list every user document.
// ============================================================

exports.listMedLifeAccounts = onCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication is required.");
  }
  if (request.auth.token.medlifeSuperAdmin !== true) {
    throw new HttpsError("permission-denied", "Only the Super Admin can view staff accounts.");
  }

  try {
    const accounts = [];
    let pageToken;
    do {
      const page = await admin.auth().listUsers(1000, pageToken);
      const profileRefs = page.users.map((user) =>
        admin.firestore().collection("users").doc(user.uid)
      );
      const profiles = profileRefs.length
        ? await admin.firestore().getAll(...profileRefs)
        : [];

      page.users.forEach((user, index) => {
        if (user.uid === MEDLIFE_SUPER_ADMIN_UID) return;
        const profile = profiles[index]?.data() || {};
        const claims = user.customClaims || {};
        accounts.push({
          uid: user.uid,
          email: user.email || "",
          displayName: user.displayName || "",
          phoneNumber: user.phoneNumber || "",
          disabled: user.disabled === true,
          role: claims.medlifeRole || profile.medlifeRole || profile.role || "user",
          active: claims.medlifeRole === "staff"
            ? claims.medlifeStaffActive === true
            : profile.medlifeStaffActive === true,
          permissions: Array.isArray(claims.medlifePermissions)
            ? claims.medlifePermissions
            : [],
          name: profile.name || profile.fullName || user.displayName || "",
          createdAt: profile.createdAt || null,
        });
      });
      pageToken = page.pageToken;
    } while (pageToken);

    return { accounts };
  } catch (error) {
    const diagnostic = {
      code: error?.code || "unknown",
      message: error?.message || String(error),
    };
    console.error("listMedLifeAccounts failed:", diagnostic, error?.stack || "");
    const isEmulator = process.env.FUNCTIONS_EMULATOR === "true";
    throw new HttpsError(
      "internal",
      isEmulator
        ? `Unable to load MedLife accounts (${diagnostic.code}): ${diagnostic.message}`
        : "Unable to load MedLife accounts.",
      isEmulator ? diagnostic : undefined,
    );
  }
});

// ============================================================
// Staff permission management (Super Admin only)
// Custom claims are the authorization source; Firestore fields
// below are staff-directory metadata only.
// ============================================================

const MEDLIFE_STAFF_PERMISSIONS = new Set([
  "dashboard.view",
  "orders.view",
  "orders.update",
  "products.view",
  "products.create",
  "products.update",
  "products.delete",
  "inventory.view",
  "inventory.manage",
  "customers.view",
  "categories.manage",
  "marketing.manage",
  "reports_finance.view",
  "staff.manage",
  "notifications.manage",
  "settings.manage",
  "activity_log.view",
  "backup.manage",
]);

exports.setMedLifeStaffPermissions = onCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication is required.");
  }

  if (request.auth.token.medlifeSuperAdmin !== true) {
    throw new HttpsError("permission-denied", "Only the Super Admin can manage staff.");
  }

  const targetUid = request.data?.targetUid;
  const active = request.data?.active ?? true;
  const requestedPermissions = request.data?.permissions;

  if (typeof targetUid !== "string" || targetUid.trim().length < 10) {
    throw new HttpsError("invalid-argument", "A valid targetUid is required.");
  }
  if (typeof active !== "boolean" || !Array.isArray(requestedPermissions)) {
    throw new HttpsError("invalid-argument", "Invalid active flag or permissions list.");
  }
  if (targetUid === MEDLIFE_SUPER_ADMIN_UID) {
    throw new HttpsError("failed-precondition", "The Super Admin cannot be modified as staff.");
  }

  const permissions = [...new Set(requestedPermissions)];
  if (
    permissions.length !== requestedPermissions.length ||
    permissions.some((permission) =>
      typeof permission !== "string" || !MEDLIFE_STAFF_PERMISSIONS.has(permission)
    )
  ) {
    throw new HttpsError("invalid-argument", "The permissions list contains invalid entries.");
  }
  if (!active && permissions.length > 0) {
    throw new HttpsError("invalid-argument", "Inactive staff must have no permissions.");
  }

  try {
    const target = await admin.auth().getUser(targetUid);
    if (target.customClaims?.medlifeSuperAdmin === true) {
      throw new HttpsError("failed-precondition", "A Super Admin cannot be managed as staff.");
    }

    const assignedPermissions = active ? permissions : [];
    await admin.auth().setCustomUserClaims(targetUid, {
      ...(target.customClaims || {}),
      medlifeRole: "staff",
      medlifePermissions: assignedPermissions,
      medlifeStaffActive: active,
    });

    await admin.firestore().collection("users").doc(targetUid).set({
      role: FieldValue.delete(),
      medlifeRole: "staff",
      medlifePermissions: assignedPermissions,
      medlifeStaffActive: active,
      staffPermissionsUpdatedAt: FieldValue.serverTimestamp(),
      staffPermissionsUpdatedBy: request.auth.uid,
    }, { merge: true });

    await recordMedLifeActivity({
      actorUid: request.auth.uid,
      action: active ? "staff.permissions_updated" : "staff.deactivated",
      targetUid,
      details: { active, permissions: assignedPermissions },
    });

    return { success: true, targetUid, active, permissions: assignedPermissions };
  } catch (error) {
    if (error instanceof HttpsError) throw error;
    console.error("setMedLifeStaffPermissions failed:", error);
    throw new HttpsError("internal", "Unable to update staff permissions.");
  }
});

// ============================================================
// Configurable notification broadcast (authorized staff/Super Admin)
// The callable validates content, sends in FCM-safe batches, and
// stores a server-authored history record for the admin dashboard.
// ============================================================

exports.sendMedLifeNotification = onCall({ timeoutSeconds: 120 }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication is required.");
  }

  const claims = request.auth.token;
  const isSuperAdmin = claims.medlifeSuperAdmin === true;
  const isAuthorizedStaff = claims.medlifeRole === "staff"
    && claims.medlifeStaffActive === true
    && Array.isArray(claims.medlifePermissions)
    && claims.medlifePermissions.includes("notifications.manage");

  if (!isSuperAdmin && !isAuthorizedStaff) {
    throw new HttpsError("permission-denied", "You are not allowed to send notifications.");
  }

  const title = typeof request.data?.title === "string" ? request.data.title.trim() : "";
  const body = typeof request.data?.body === "string" ? request.data.body.trim() : "";

  if (!title || title.length > 80) {
    throw new HttpsError("invalid-argument", "Title is required and must be 80 characters or fewer.");
  }
  if (!body || body.length > 240) {
    throw new HttpsError("invalid-argument", "Message is required and must be 240 characters or fewer.");
  }

  try {
    const snapshot = await admin.firestore().collection("users").get();
    const tokens = [...new Set(snapshot.docs
      .map((doc) => doc.data().fcmToken)
      .filter((token) => typeof token === "string" && token.trim())
      .map((token) => token.trim()))];

    let sent = 0;
    let failed = 0;
    for (let offset = 0; offset < tokens.length; offset += 500) {
      const batch = tokens.slice(offset, offset + 500);
      const result = await admin.messaging().sendEachForMulticast({
        tokens: batch,
        notification: { title, body },
      });
      sent += result.successCount;
      failed += result.failureCount;
    }

    const notificationRef = await admin.firestore().collection("notificationBroadcasts").add({
      title,
      body,
      createdAt: FieldValue.serverTimestamp(),
      createdBy: request.auth.uid,
      recipientCount: tokens.length,
      sent,
      failed,
      channel: "push",
    });

    await recordMedLifeActivity({
      actorUid: request.auth.uid,
      action: "notifications.broadcast_sent",
      details: { sent, failed, recipientCount: tokens.length, notificationId: notificationRef.id },
    });

    return {
      success: true,
      notificationId: notificationRef.id,
      recipientCount: tokens.length,
      sent,
      failed,
    };
  } catch (error) {
    console.error("sendMedLifeNotification failed:", error);
    throw new HttpsError("internal", "Unable to send the notification broadcast.");
  }
});


// ============================================================
// Customer checkout: authoritative server-side pricing and order creation.
// Products are stored in the existing uppercase Products collection.
// Stock is intentionally NOT decremented here; it is reserved atomically
// when an authorized admin moves the order to processing.
// ============================================================

exports.createCustomerOrder = onCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in before placing an order.");
  }

  const uid = request.auth.uid;
  const input = request.data || {};
  const name = typeof input.name === "string" ? input.name.trim() : "";
  const phone = typeof input.phone === "string" ? input.phone.trim() : "";
  const addressTitle = typeof input.addressTitle === "string" ? input.addressTitle.trim() : "";
  const governorate = typeof input.governorate === "string" ? input.governorate.trim() : "";
  const address = typeof input.address === "string" ? input.address.trim() : "";
  const promoCode = typeof input.promoCode === "string" ? input.promoCode.trim() : "";
  const rawItems = input.items;

  if (!name || name.length > 120 || !phone || phone.length > 40 ||
      !addressTitle || addressTitle.length > 100 || !governorate ||
      governorate.length > 100 || !address || address.length > 500) {
    throw new HttpsError("invalid-argument", "Please provide valid contact and delivery details.");
  }
  if (!Array.isArray(rawItems) || rawItems.length < 1 || rawItems.length > 50) {
    throw new HttpsError("invalid-argument", "The cart is empty or contains too many items.");
  }

  const parsedItems = [];
  const requestedStock = new Map();
  for (const item of rawItems) {
    const productId = typeof item?.productId === "string" ? item.productId.trim() : "";
    const size = typeof item?.size === "string" ? item.size.trim() : "";
    const quantity = item?.quantity;
    if (!productId || productId.length > 150 || !size || size.length > 20 ||
        !Number.isInteger(quantity) || quantity < 1 || quantity > 20) {
      throw new HttpsError("invalid-argument", "A cart item is invalid. Remove and re-add older cart items.");
    }
    parsedItems.push({ productId, size, quantity });
    const stockKey = productId + "::" + size;
    requestedStock.set(stockKey, (requestedStock.get(stockKey) || 0) + quantity);
  }

  const db = admin.firestore();
  const productRefs = [...new Set(parsedItems.map((item) => item.productId))]
    .map((id) => db.collection("Products").doc(id));
  const productSnapshots = await db.getAll(...productRefs);
  const products = new Map(productSnapshots.map((snap) => [snap.id, snap]));
  let subtotal = 0;
  const orderItems = [];

  for (const item of parsedItems) {
    const product = products.get(item.productId);
    if (!product || !product.exists) {
      throw new HttpsError("failed-precondition", "A product in your cart is no longer available.");
    }
    const data = product.data() || {};
    const price = data.price;
    const sizes = Array.isArray(data.sizes) ? data.sizes : [];
    const stockBySize = data.stockBySize && typeof data.stockBySize === "object"
      ? data.stockBySize : null;
    const combinedQuantity = requestedStock.get(item.productId + "::" + item.size) || item.quantity;
    if (typeof price !== "number" || !Number.isFinite(price) || price < 0 ||
        !sizes.includes(item.size) || !stockBySize ||
        typeof stockBySize[item.size] !== "number" ||
        !Number.isInteger(stockBySize[item.size]) || stockBySize[item.size] < combinedQuantity) {
      throw new HttpsError("failed-precondition", "A selected size is unavailable or has insufficient stock.");
    }
    subtotal += price * item.quantity;
    orderItems.push({
      productId: product.id,
      name: typeof data.name === "string" ? data.name : "Product",
      price,
      quantity: item.quantity,
      image: typeof data.image === "string" ? data.image : "",
      size: item.size,
    });
  }

  let discount = 0;
  if (promoCode) {
    if (promoCode.length > 80) {
      throw new HttpsError("invalid-argument", "Promo code is invalid.");
    }
    const promoSnap = await db.collection("promoCodes").doc(promoCode).get();
    const percent = promoSnap.exists ? promoSnap.data()?.discount : null;
    if (typeof percent !== "number" || !Number.isFinite(percent) || percent < 0 || percent > 100) {
      throw new HttpsError("failed-precondition", "Promo code is invalid.");
    }
    discount = Math.min(subtotal, subtotal * percent / 100);
  }

  const feeSnap = await db.collection("deliveryFees").doc(governorate).get();
  const fee = feeSnap.exists ? feeSnap.data()?.fee : 0;
  if (typeof fee !== "number" || !Number.isFinite(fee) || fee < 0) {
    throw new HttpsError("failed-precondition", "Delivery fee is not configured correctly.");
  }

  const total = Math.max(0, subtotal - discount) + fee;
  const orderRef = db.collection("orders").doc();
  await orderRef.create({
    userId: uid,
    name,
    phone,
    addressTitle,
    governorate,
    address,
    items: orderItems,
    subtotal,
    shipping: fee,
    discount,
    promoCode: promoCode || null,
    total,
    status: "pending",
    stockDeducted: false,
    orderedAt: FieldValue.serverTimestamp(),
    deliveredAt: null,
    orderNumber: "#ORD-" + Date.now(),
  });

  return { success: true, orderId: orderRef.id, subtotal, shipping: fee, discount, total };
});

// ============================================================
// Order fulfillment status + stock adjustment in one transaction.
// Stock is deducted on first transition to processing and restored
// if a stock-deducted order is cancelled.
// ============================================================

exports.setMedLifeOrderStatus = onCall(async (request) => {
  if (!request.auth) throw new HttpsError("unauthenticated", "Authentication is required.");
  const claims = request.auth.token || {};
  const uid = request.auth.uid;
  const targetStatus = request.data?.status;
  const orderId = request.data?.orderId;
  const validStatuses = ["pending", "processing", "shipped", "delivered", "cancelled"];
  if (typeof orderId !== "string" || !orderId.trim() || !validStatuses.includes(targetStatus)) {
    throw new HttpsError("invalid-argument", "Order ID or status is invalid.");
  }

  const db = admin.firestore();
  const userRef = db.collection("users").doc(uid);
  const orderRef = db.collection("orders").doc(orderId);
  const allowedStaff = claims.medlifeRole === "staff" &&
    claims.medlifeStaffActive === true &&
    Array.isArray(claims.medlifePermissions) &&
    claims.medlifePermissions.includes("orders.update");

  await db.runTransaction(async (transaction) => {
    const [userSnap, orderSnap] = await Promise.all([
      transaction.get(userRef),
      transaction.get(orderRef),
    ]);
    const legacyAdmin = userSnap.exists && userSnap.data()?.role === "admin";
    if (claims.medlifeSuperAdmin !== true && !allowedStaff && !legacyAdmin) {
      throw new HttpsError("permission-denied", "You are not allowed to update orders.");
    }
    if (!orderSnap.exists) throw new HttpsError("not-found", "Order not found.");

    const order = orderSnap.data() || {};
    const oldStatus = order.status || "pending";
    const stockDeducted = order.stockDeducted === true;
    if (oldStatus === targetStatus) return;
    if (oldStatus === "delivered" || oldStatus === "cancelled") {
      throw new HttpsError("failed-precondition", "This order is already closed.");
    }
    const allowedTransitions = {
      pending: ["processing", "cancelled"],
      processing: ["shipped", "delivered", "cancelled"],
      shipped: ["delivered", "cancelled"],
    };
    if (!(allowedTransitions[oldStatus] || []).includes(targetStatus)) {
      throw new HttpsError("failed-precondition", "Invalid order status transition.");
    }

    const items = Array.isArray(order.items) ? order.items : [];
    const adjustStock = (targetStatus === "processing" && !stockDeducted) ||
      (targetStatus === "cancelled" && stockDeducted);
    const productRefs = adjustStock
      ? [...new Set(items.map((item) => item?.productId).filter((id) => typeof id === "string"))]
        .map((id) => db.collection("Products").doc(id))
      : [];
    const productSnaps = productRefs.length ? await Promise.all(productRefs.map((ref) => transaction.get(ref))) : [];
    const productMap = new Map(productSnaps.map((snap) => [snap.id, snap]));

    if (adjustStock) {
      if (productMap.size !== new Set(items.map((item) => item?.productId)).size) {
        throw new HttpsError("failed-precondition", "Some order products cannot be found.");
      }
      const deltas = new Map();
      for (const item of items) {
        const key = item.productId + "::" + item.size;
        deltas.set(key, (deltas.get(key) || 0) + item.quantity * (targetStatus === "processing" ? -1 : 1));
      }
      for (const [key, delta] of deltas) {
        const [productId, size] = key.split("::");
        const snap = productMap.get(productId);
        const data = snap.data() || {};
        const stock = data.stockBySize || {};
        const current = stock[size];
        if (!Number.isInteger(current) || current + delta < 0) {
          throw new HttpsError("failed-precondition", "Insufficient stock to process this order.");
        }
        transaction.update(snap.ref, {
          ["stockBySize." + size]: current + delta,
          inventoryUpdatedAt: FieldValue.serverTimestamp(),
        });
      }
    }

    const orderUpdate = {
      status: targetStatus,
      updatedAt: FieldValue.serverTimestamp(),
    };
    if (targetStatus === "processing") orderUpdate.stockDeducted = true;
    if (targetStatus === "cancelled") orderUpdate.stockDeducted = false;
    if (targetStatus === "delivered") orderUpdate.deliveredAt = FieldValue.serverTimestamp();
    transaction.update(orderRef, orderUpdate);
  });

  return { success: true, orderId, status: targetStatus };
});
