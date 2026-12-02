// CouponOS — Supabase data layer (v2)
//
// Reads:  logged-in users read through Row Level Security or api_* functions.
// Writes: ALWAYS through api_* database functions. The database checks who is
//         logged in (session token header) and their role — the browser can
//         no longer write to any table directly.
import { supabase, setSessionToken } from './supabase';
import { newRequestId } from '../utils/requestId';

// ── Mappers (database snake_case → app camelCase) ───────────────────────────
const mapSite = (r) => r ? ({ id: r.id, name: r.name, location: r.location, status: r.status, smsEnabled: r.sms_enabled !== false, subscriptionExpiry: r.subscription_expiry || null }) : null;
const mapProfile = (r) => r ? ({ id: r.id, name: r.name, validityDays: r.validity_days, price: Number(r.price), salePrice: Number(r.sale_price), costPrice: Number(r.cost_price), description: r.description, status: r.status }) : null;
const mapUser = (r) => r ? ({ id: r.id, username: r.username, role: r.role, name: r.name, twoFAEnabled: r.two_fa_enabled, isActive: r.is_active !== false }) : null;
const mapUserSite = (r) => r ? ({ userId: r.user_id, siteId: r.site_id }) : null;
const mapSitePrice = (r) => r ? ({ siteId: r.site_id, profileId: r.profile_id, salePrice: Number(r.sale_price), costPrice: Number(r.cost_price) }) : null;
const mapCoupon = (r) => r ? ({ id: r.id, code: r.code, profileId: r.profile_id, siteId: r.site_id, cost: Number(r.cost), salePrice: Number(r.sale_price), isFree: !!r.is_free, status: r.status, soldByUserId: r.sold_by_user_id, customerName: r.customer_name, customerPhone: r.customer_phone, soldAt: r.sold_at, createdAt: r.created_at, history: [] }) : null;
const mapWallet = (r) => r ? ({ id: r.id, ownerId: r.owner_id, ownerType: r.owner_type, siteId: r.site_id, balance: Number(r.balance) }) : null;
const mapTransaction = (r) => r ? ({ id: r.id, fromWalletId: r.from_wallet_id, toWalletId: r.to_wallet_id, amount: Number(r.amount), type: r.type, siteId: r.site_id, relatedTransactionId: r.related_transaction_id, remarks: r.remarks, createdByUserId: r.created_by_user_id, timestamp: r.timestamp }) : null;
const mapAuditLog = (r) => r ? ({ id: r.id, userId: r.user_id, action: r.action, details: r.details, timestamp: r.timestamp }) : null;
const mapSettings = (r) => r ? ({
  lowStockThreshold: r.low_stock_threshold,
  telegramWebhookUrl: r.telegram_webhook_url || '',
  whatsappNotificationEnabled: !!r.whatsapp_notification_enabled,
  twoFactorEnabled: !!r.two_factor_enabled,
  smsProvider:       r.sms_provider       || 'twilio',
  twilioAccountSid:  r.twilio_account_sid || '',
  twilioAuthToken:   r.twilio_auth_token  || '',
  twilioFromNumber:  r.twilio_from_number || '',
  msegatUserName:    r.msegat_user_name   || '',
  msegatApiKey:      r.msegat_api_key     || '',
  msegatSenderName:  r.msegat_sender_name || '',
}) : {
  lowStockThreshold: 5, telegramWebhookUrl: '', whatsappNotificationEnabled: false, twoFactorEnabled: false,
  smsProvider: 'twilio', twilioAccountSid: '', twilioAuthToken: '', twilioFromNumber: '',
  msegatUserName: '', msegatApiKey: '', msegatSenderName: '',
};
// cash_collections stay snake_case (CashCollection.jsx reads both spellings)
const mapCashCollection = (r) => ({ ...r, amount: Number(r.amount) });

export const isSiteSubscriptionActive = (site) => {
  if (!site || !site.subscription_expiry) return true;
  return new Date(site.subscription_expiry).getTime() > Date.now();
};

// ── Errors ──────────────────────────────────────────────────────────────────
let sessionExpiredHandler = null;
export const onSessionExpired = (fn) => { sessionExpiredHandler = fn; };

const toError = (error) => {
  const raw = error?.message || String(error || 'Unknown error');
  if (/Failed to fetch|NetworkError|Load failed/i.test(raw)) {
    return new Error('No connection to the server. Check the internet and try again.');
  }
  const e = new Error(raw.replace(/^SESSION_EXPIRED:\s*/, ''));
  if (raw.startsWith('SESSION_EXPIRED') || error?.code === '28000') {
    e.sessionExpired = true;
    if (sessionExpiredHandler) sessionExpiredHandler();
  }
  if (raw.startsWith('REPEAT_SALE|')) {
    const [, code, seconds, sellerId] = raw.split('|');
    e.repeatSale = { code, seconds: Number(seconds) || 0, sellerId };
    e.message = `This phone number already received coupon ${code} ${seconds}s ago.`;
  }
  return e;
};

const rpc = async (fn, args = {}) => {
  const { data, error } = await supabase.rpc(fn, args);
  if (error) throw toError(error);
  return data;
};

const select = async (query) => {
  const { data, error } = await query;
  if (error) throw toError(error);
  return data || [];
};

// ── Auth ────────────────────────────────────────────────────────────────────
export const login = async (username, password) => {
  const res = await rpc('api_login', { p_username: username, p_password: password });
  if (!res?.ok) return { success: false, error: res?.error || 'Invalid username or password' };
  setSessionToken(res.token);
  return { success: true, user: mapUser(res.user) };
};

export const logout = async () => {
  try { await supabase.rpc('api_logout'); } catch { /* ignore */ }
  setSessionToken(null);
};

export const getMe = async () => {
  const data = await rpc('api_me');
  return data ? mapUser(data) : null;
};

// ── App shell data (ONE request) ────────────────────────────────────────────
export const getDb = async () => {
  const d = await rpc('api_bootstrap');
  return {
    sites: (d.sites || []).map(mapSite),
    couponProfiles: (d.coupon_profiles || []).map(mapProfile),
    users: (d.users || []).map(mapUser),
    userSites: (d.user_sites || []).map(mapUserSite),
    sitePrices: (d.site_prices || []).map(mapSitePrice),
    // Coupons are never bulk-loaded; pages use getCouponsPage()/getStockCounts().
    coupons: [],
    wallets: (d.wallets || []).map(mapWallet),
    transactions: (d.transactions || []).map(mapTransaction),
    auditLogs: (d.audit_logs || []).map(mapAuditLog),
    settings: mapSettings(d.settings),
    cashCollections: (d.cash_collections || []).map(mapCashCollection),
  };
};

// ── Targeted refresh helpers ────────────────────────────────────────────────
export const getWallets = async () => (await rpc('api_wallets') || []).map(mapWallet);
export const getTransactions = async () => (await rpc('api_recent', { p_what: 'transactions' }) || []).map(mapTransaction);
export const getCashCollections = async () => (await rpc('api_recent', { p_what: 'cash_collections' }) || []).map(mapCashCollection);
export const getAuditLogs = async () => (await rpc('api_recent', { p_what: 'audit_logs' }) || []).map(mapAuditLog);
export const getSites = async () => (await select(supabase.from('sites').select('*').order('name'))).map(mapSite);
export const getSitePrices = async () => (await select(supabase.from('site_prices').select('*'))).map(mapSitePrice);
export const getUserSites = async () => (await select(supabase.from('user_sites').select('*'))).map(mapUserSite);
export const getCouponProfiles = async () => (await select(supabase.from('coupon_profiles').select('*').order('name'))).map(mapProfile);
export const getSettings = async () => mapSettings((await select(supabase.from('settings').select('*').order('id').limit(1)))[0]);
export const getUsers = async () => (await getDb()).users;

// ── Coupons (server-side filtering + paging) ────────────────────────────────
export const getCouponHistory = async (couponId) => {
  const data = await select(supabase.from('coupon_history').select('*').eq('coupon_id', couponId).order('timestamp', { ascending: true }));
  return data.map(h => ({ action: h.action, details: h.details, user: h.user_id, timestamp: h.timestamp }));
};

// Characters that would break PostgREST's or=(...) filter syntax
const cleanSearch = (s) => (s || '').replace(/[,()"\\*%:]/g, ' ').trim();

export const getCouponsPage = async ({
  siteIds = null, profileId = null, sellerId = null, status = null,
  dateFrom = null, dateTo = null, search = null, page = 1, pageSize = 50,
} = {}) => {
  let query = supabase.from('coupons').select('*', { count: 'exact' });
  if (siteIds && siteIds.length) query = query.in('site_id', siteIds);
  if (profileId) query = query.eq('profile_id', profileId);
  if (sellerId)  query = query.eq('sold_by_user_id', sellerId);
  if (status)    query = query.eq('status', status);
  if (dateFrom)  query = query.gte('sold_at', dateFrom);
  if (dateTo)    query = query.lte('sold_at', dateTo);
  const q = cleanSearch(search);
  if (q) query = query.or(`code.ilike.%${q}%,customer_name.ilike.%${q}%,customer_phone.ilike.%${q}%`);

  const from = Math.max(0, (page - 1) * pageSize);
  const { data, count, error } = await query
    .order('sold_at', { ascending: false, nullsFirst: false })
    .order('id', { ascending: false })
    .range(from, from + pageSize - 1);
  if (error) throw toError(error);
  return { coupons: (data || []).map(mapCoupon), totalCount: count || 0 };
};

export const getStockCounts = async () => {
  const data = await rpc('api_stock_counts');
  return (data || []).map(r => ({ siteId: r.site_id, profileId: r.profile_id, status: r.status, count: Number(r.count) }));
};

export const getCouponsSummary = async ({
  siteIds = null, profileId = null, sellerId = null, status = null, dateFrom = null, dateTo = null, search = null,
} = {}) => {
  const d = await rpc('api_sales_summary', {
    p_site_ids: siteIds && siteIds.length ? siteIds : null,
    p_profile_id: profileId, p_seller_id: sellerId, p_status: status,
    p_from: dateFrom, p_to: dateTo, p_search: cleanSearch(search) || null,
  });
  return { totalRevenue: Number(d.total_revenue) || 0, totalCost: Number(d.total_cost) || 0, totalSales: Number(d.total_sales) || 0 };
};

// Individual sold coupons (one request). Use for short ranges / detail tables.
export const getSalesAnalyticsData = async ({
  siteIds = null, profileId = null, sellerId = null, dateFrom = null, dateTo = null,
} = {}) => {
  const rows = await rpc('api_sales_rows', {
    p_site_ids: siteIds && siteIds.length ? siteIds : null,
    p_from: dateFrom, p_to: dateTo, p_seller_id: sellerId, p_profile_id: profileId,
  });
  return (rows || []).map(r => ({
    code: r[0], salePrice: Number(r[1]) || 0, cost: Number(r[2]) || 0, soldAt: r[3],
    profileId: r[4], siteId: r[5], soldByUserId: r[6], isFree: !!r[7], count: 1,
  }));
};

// Sales grouped per Dubai day + site + profile + seller (dashboards).
// Each row has `count` (coupons) and `salePrice` (= revenue of the group).
export const getSalesDaily = async ({ siteIds = null, dateFrom = null } = {}) => {
  const rows = await rpc('api_sales_daily', {
    p_site_ids: siteIds && siteIds.length ? siteIds : null, p_from: dateFrom,
  });
  return (rows || []).map(r => ({
    day: r[0], soldAt: `${r[0]}T12:00:00+04:00`, siteId: r[1], profileId: r[2], soldByUserId: r[3],
    isFree: !!r[4], count: Number(r[5]) || 0, salePrice: Number(r[6]) || 0, cost: Number(r[7]) || 0,
  }));
};

// ── Selling ─────────────────────────────────────────────────────────────────
// requestId: one id per sale attempt (same id on retry/double-click → same result)
// allowRepeat: true after the seller confirmed a 2nd sale to the same phone
export const sellCoupon = async (siteId, profileId, customerName, customerPhone, remarks, isFree = false, requestId, allowRepeat = false) => {
  const r = await rpc('api_sell_coupon', {
    p_site_id: siteId,
    p_profile_id: profileId,
    p_customer_name: customerName || '',
    p_customer_phone: customerPhone || '',
    p_remarks: remarks || '',
    p_is_free: !!isFree,
    p_request_id: requestId,
    p_allow_repeat: !!allowRepeat,
  });
  return {
    success: true,
    transactionId: r.transaction_id,
    couponCode: r.coupon_code,
    isFree: !!r.is_free,
    salePrice: Number(r.sale_price) || 0,
    soldAt: r.sold_at,
    duplicateRequest: !!r.duplicate_request,
    remaining: r.remaining,
    threshold: r.threshold,
    lowStockAlert: r.low_stock_alert || null,
    siteName: r.site_name,
    profileName: r.profile_name,
  };
};

// ── Cash collection (rules are enforced in the database) ───────────────────
const collect = async (collectedFromUserId, amount, siteId, remarks, requestId) => {
  const r = await rpc('api_collect_cash', {
    p_from_user_id: collectedFromUserId,
    p_amount: Number(amount),
    p_site_id: siteId || null,
    p_remarks: remarks || '',
    p_request_id: requestId || newRequestId(),
  });
  return { success: true, transactionId: r.transaction_id, duplicateRequest: !!r.duplicate_request };
};

// eslint-disable-next-line no-unused-vars
export const collectCashFromStaff = (collectedByUserId, fromId, amount, siteId, remarks, requestId) => collect(fromId, amount, siteId, remarks, requestId);
// eslint-disable-next-line no-unused-vars
export const collectCashFromSuperStaff = (collectedByUserId, fromId, splits, remarks, requestId) => {
  const total = (splits || []).reduce((s, x) => s + Number(x.amount || 0), 0);
  return collect(fromId, total, splits?.[0]?.siteId || null, remarks, requestId);
};
// eslint-disable-next-line no-unused-vars
export const collectCashFromManager = (collectedByUserId, fromId, amount, siteId, remarks, requestId) => collect(fromId, amount, siteId, remarks, requestId);
// eslint-disable-next-line no-unused-vars
export const collectCashFromOwner = (collectedByUserId, fromId, amount, siteId, remarks, requestId) => collect(fromId, amount, siteId, remarks, requestId);

// ── Wallets / ledger ────────────────────────────────────────────────────────
export const walletAdjustment = (walletId, amount, remarks) =>
  rpc('api_wallet_adjustment', { p_wallet_id: walletId, p_amount: Number(amount), p_remarks: remarks || '' });

export const reverseTransaction = async (transactionId, _byUserId, reason) => {
  const r = await rpc('api_reverse_transaction', { p_transaction_id: transactionId, p_reason: reason || '' });
  return { success: true, transactionId: r.transaction_id };
};

// ── Coupon stock (Admin) ────────────────────────────────────────────────────
// csvLines: "code, profile[, cost, salePrice]"
export const importCoupons = async (csvLines, _byUserId, siteId = null) => {
  const rows = [];
  const errors = [];
  csvLines.forEach((line, i) => {
    const parts = String(line).split(',').map(s => s.trim());
    const [code, profile, cost, salePrice] = parts;
    if (!code || !profile) { errors.push(`Row ${i + 1}: Need code and profile`); return; }
    rows.push({ code, profile, cost: cost || '', sale_price: salePrice || '' });
  });

  const CHUNK = 2000;
  let count = 0;
  for (let i = 0; i < rows.length; i += CHUNK) {
    const r = await rpc('api_import_coupons', { p_site_id: siteId, p_rows: rows.slice(i, i + CHUNK) });
    count += r.count || 0;
    (r.errors || []).forEach(msg => {
      // re-number rows to match the original paste when chunked
      errors.push(msg.replace(/^Row (\d+)/, (_, n) => `Row ${Number(n) + i}`));
    });
  }
  const rowNo = (m) => Number((/^Row (\d+)/.exec(m) || [])[1]) || 0;
  errors.sort((a, b) => rowNo(a) - rowNo(b));
  return { success: true, count, errors };
};

export const bulkDeleteCoupons = async (couponIds) => {
  if (!couponIds || couponIds.length === 0) return { count: 0, skippedSold: 0 };
  const r = await rpc('api_delete_coupons', { p_ids: couponIds });
  return { count: r.count, skippedSold: r.skipped_sold };
};

export const deleteCoupon = async (couponId) => {
  const r = await bulkDeleteCoupons([couponId]);
  if (r.skippedSold) throw new Error('Sold coupons cannot be deleted (they are part of the sales records).');
  return r;
};

// ── Sites / profiles / prices (Admin) ───────────────────────────────────────
export const addSite = (name, location) => rpc('api_add_site', { p_name: name, p_location: location || '' });
export const deleteSite = (siteId) => rpc('api_delete_site', { p_site_id: siteId });
export const updateSiteSmsEnabled = (siteId, enabled) => rpc('api_update_site_sms', { p_site_id: siteId, p_enabled: !!enabled });
export const updateSiteSubscription = (siteId, expiryIso) => rpc('api_update_site_subscription', { p_site_id: siteId, p_expiry: expiryIso || null });

export const addCouponProfile = (profile) => rpc('api_add_profile', {
  p_name: profile.name,
  p_validity_days: parseInt(profile.validityDays, 10) || 0,
  p_price: Number(profile.price ?? profile.salePrice) || 0,
  p_sale_price: Number(profile.salePrice) || 0,
  p_cost_price: Number(profile.costPrice) || 0,
  p_description: profile.description || '',
});
export const deleteCouponProfile = (profileId) => rpc('api_delete_profile', { p_profile_id: profileId });

export const updateSitePrice = (siteId, profileId, salePrice, costPrice) =>
  rpc('api_set_site_price', { p_site_id: siteId, p_profile_id: profileId, p_sale_price: Number(salePrice), p_cost_price: Number(costPrice) });
export const assignProfileToSite = (siteId, profileId) =>
  rpc('api_set_site_price', { p_site_id: siteId, p_profile_id: profileId, p_sale_price: null, p_cost_price: null });
export const unassignProfileFromSite = (siteId, profileId) =>
  rpc('api_unassign_profile', { p_site_id: siteId, p_profile_id: profileId });

// ── Users (Admin) ───────────────────────────────────────────────────────────
export const addUser = (user, siteIds = []) => rpc('api_add_user', {
  p_username: user.username, p_password: user.password, p_role: user.role, p_name: user.name, p_site_ids: siteIds || [],
});
export const deleteUser = async (userId) => {
  const r = await rpc('api_delete_user', { p_user_id: userId });
  return { deleted: !!r.deleted, disabled: !!r.disabled };
};
export const resetUserPassword = (userId, newPassword) =>
  rpc('api_reset_user_password', { p_user_id: userId, p_new_password: newPassword });
export const linkUserToSite = (userId, siteId) => rpc('api_link_user_site', { p_user_id: userId, p_site_id: siteId });
export const unlinkUserFromSite = (userId, siteId) => rpc('api_unlink_user_site', { p_user_id: userId, p_site_id: siteId });

// ── Settings (Admin) ────────────────────────────────────────────────────────
export const updateSettings = (settings) => rpc('api_update_settings', { p: settings });
export const resetDb = () => rpc('api_reset_database');
