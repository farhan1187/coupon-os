import React, { createContext, useContext, useState, useEffect, useCallback, useMemo, useRef } from 'react';
import * as mockDb from '../db/mockDb';
import { supabase, getSessionToken, setSessionToken } from '../db/supabase';

const AppContext = createContext();

const EMPTY_DB = {
  sites: [], couponProfiles: [], users: [], userSites: [],
  sitePrices: [], coupons: [], wallets: [], transactions: [],
  auditLogs: [], settings: { lowStockThreshold: 5, telegramWebhookUrl: '', whatsappNotificationEnabled: false, twoFactorEnabled: false },
  cashCollections: []
};

// Roles that see all sites (no site-locking)
const GLOBAL_ROLES = ['Admin'];

export const AppProvider = ({ children }) => {
  const [dbState, setDbState]           = useState(EMPTY_DB);
  const [stockCounts, setStockCounts]   = useState([]);
  const [loading, setLoading]           = useState(true);
  const [currentUser, setCurrentUser]   = useState(null);
  const [selectedSiteId, setSelectedSiteId] = useState('all');
  const [searchQuery, setSearchQuery]   = useState('');
  const [theme, setTheme]               = useState('light');
  const [notifications, setNotifications] = useState([]);
  const [unreadNotifications, setUnreadNotifications] = useState(true);
  const [toastMessage, setToastMessage] = useState(null);

  const toastTimer = useRef(null);
  const showToast = useCallback((message) => {
    setToastMessage(message);
    clearTimeout(toastTimer.current);
    toastTimer.current = setTimeout(() => setToastMessage(null), 3000);
  }, []);

  // ONE request for the app shell + one for stock counts (was 11+ requests)
  const refreshDbState = useCallback(async () => {
    try {
      const [db, sc] = await Promise.all([
        mockDb.getDb(),
        mockDb.getStockCounts()
      ]);
      setDbState(db);
      setStockCounts(sc);
      return db;
    } catch (e) {
      console.error('Failed to load DB:', e);
      if (!e.sessionExpired) showToast(e.message || 'Database connection error');
    }
  }, []);

  // Any request that finds the session expired/revoked sends the user back
  // to the login screen (e.g. password reset by Admin, account disabled).
  useEffect(() => {
    mockDb.onSessionExpired(() => {
      setSessionToken(null);
      setCurrentUser(null);
      setDbState(EMPTY_DB);
      showToast('Session expired. Please log in again.');
    });
  }, []);

  // ── Targeted refresh helpers — only re-fetch the table(s) that changed ────
  // These replace refreshDbState() after write operations so we stop
  // re-downloading all 11 tables when only 1–2 actually changed.
  // Pattern: setDbState(prev => ({ ...prev, ...patch })) merges in just the
  // updated slices without touching any other cached table.

  const _patchDb = useCallback((patch) =>
    setDbState(prev => ({ ...prev, ...patch })), []);

  // wallets only (wallet adjustment)
  const _refreshWallets = useCallback(async () => {
    try { _patchDb({ wallets: await mockDb.getWallets() }); }
    catch (e) { console.error('_refreshWallets:', e); }
  }, [_patchDb]);

  // wallets + recent transactions (reversal, wallet adjustment)
  const _refreshWalletsAndTx = useCallback(async () => {
    try {
      const [wallets, transactions] = await Promise.all([
        mockDb.getWallets(), mockDb.getTransactions(),
      ]);
      _patchDb({ wallets, transactions });
    } catch (e) { console.error('_refreshWalletsAndTx:', e); }
  }, [_patchDb]);

  // wallets + transactions + cash_collections (after any collectCash* action)
  // CashCollection.jsx reads db.cashCollections to show the collection list —
  // without refreshing it the page shows stale data until a full reload.
  const _refreshWalletsAndCollections = useCallback(async () => {
    try {
      const [wallets, transactions, cashCollections] = await Promise.all([
        mockDb.getWallets(), mockDb.getTransactions(), mockDb.getCashCollections(),
      ]);
      _patchDb({ wallets, transactions, cashCollections });
    } catch (e) { console.error('_refreshWalletsAndCollections:', e); }
  }, [_patchDb]);

  // wallets + stock counts (after a sale)
  const _refreshWalletsAndStock = useCallback(async () => {
    try {
      const [wallets, sc] = await Promise.all([
        mockDb.getWallets(), mockDb.getStockCounts(),
      ]);
      _patchDb({ wallets });
      setStockCounts(sc);
    } catch (e) { console.error('_refreshWalletsAndStock:', e); }
  }, [_patchDb]);

  // site_prices only (price update / profile assign/unassign)
  const _refreshSitePrices = useCallback(async () => {
    try { _patchDb({ sitePrices: await mockDb.getSitePrices() }); }
    catch (e) { console.error('_refreshSitePrices:', e); }
  }, [_patchDb]);

  // sites only (SMS toggle, subscription change)
  const _refreshSites = useCallback(async () => {
    try { _patchDb({ sites: await mockDb.getSites() }); }
    catch (e) { console.error('_refreshSites:', e); }
  }, [_patchDb]);

  // sites + user_sites (add/delete site)
  const _refreshSitesAndUserSites = useCallback(async () => {
    try {
      const [sites, userSites] = await Promise.all([
        mockDb.getSites(), mockDb.getUserSites(),
      ]);
      _patchDb({ sites, userSites });
    } catch (e) { console.error('_refreshSitesAndUserSites:', e); }
  }, [_patchDb]);

  // user_sites only (link/unlink user from site)
  const _refreshUserSites = useCallback(async () => {
    try { _patchDb({ userSites: await mockDb.getUserSites() }); }
    catch (e) { console.error('_refreshUserSites:', e); }
  }, [_patchDb]);

  // users + user_sites + wallets (add/delete user)
  const _refreshUsersAndWallets = useCallback(async () => {
    try {
      const [users, userSites, wallets] = await Promise.all([
        mockDb.getUsers(), mockDb.getUserSites(), mockDb.getWallets(),
      ]);
      _patchDb({ users, userSites, wallets });
    } catch (e) { console.error('_refreshUsersAndWallets:', e); }
  }, [_patchDb]);

  // coupon_profiles + site_prices (add/delete profile)
  const _refreshProfilesAndPrices = useCallback(async () => {
    try {
      const [couponProfiles, sitePrices] = await Promise.all([
        mockDb.getCouponProfiles(), mockDb.getSitePrices(),
      ]);
      _patchDb({ couponProfiles, sitePrices });
    } catch (e) { console.error('_refreshProfilesAndPrices:', e); }
  }, [_patchDb]);

  // settings only
  const _refreshSettings = useCallback(async () => {
    try { _patchDb({ settings: await mockDb.getSettings() }); }
    catch (e) { console.error('_refreshSettings:', e); }
  }, [_patchDb]);

  // stock counts only (import/delete coupons)
  const _refreshStock = useCallback(async () => {
    try { setStockCounts(await mockDb.getStockCounts()); }
    catch (e) { console.error('_refreshStock:', e); }
  }, []);

  // ── Initial load ───────────────────────────────────────────────────────────
  // KEY FIX: load db FIRST, then restore session from it — no blank-screen window
  useEffect(() => {
    const init = async () => {
      setLoading(true);

      // ── Keep-alive ping (Free plan guard) ─────────────────────────────────
      // Supabase Free/Nano projects pause after 7 days of inactivity, causing a
      // 20–30 s cold-start delay on the FIRST real query. Fire a cheap 1-row
      // ping here so that delay is absorbed during the loading spinner rather
      // than hanging the app silently after the user logs in.
      // The ping is fire-and-forget; errors are ignored — getDb() below is
      // the authoritative load and handles its own errors.
      // Old versions stored the whole user (incl. password) in the browser — remove it.
      try { localStorage.removeItem('coupon_session_user'); } catch { /* ignore */ }

      if (getSessionToken()) {
        try {
          // The database decides whether the saved session is still valid.
          const me = await mockDb.getMe();
          if (me) {
            const freshDb = await refreshDbState();
            if (freshDb) {
              if (GLOBAL_ROLES.includes(me.role)) {
                setSelectedSiteId('all');
              } else {
                const assignedSites = (freshDb.userSites || [])
                  .filter(us => us.userId === me.id)
                  .map(us => us.siteId);
                setSelectedSiteId(assignedSites.length > 0 ? assignedSites[0] : 'none');
              }
              setCurrentUser(me);
            }
          } else {
            setSessionToken(null);
          }
        } catch (e) {
          console.error('Session restore failed:', e);
          if (!e.sessionExpired) showToast(e.message || 'Database connection error');
        }
      }
      setLoading(false);
    };
    init();
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // ── Live updates ──────────────────────────────────────────────────────────
  // The database sends a tiny signal after every action ({type, site_id} only —
  // see app_notify in the SQL). We collect signals for 0.8 s, then re-load ONLY
  // what changed, through the secured functions:
  //   sale  → stock counts + wallets      stock → stock counts
  //   cash  → wallets + ledger + collections
  //   setup → everything (sites, users, prices, settings…)
  // `liveTick` goes up when sales/stock/cash at one of MY sites changed; pages
  // that show their own lists (dashboard, sales log, POS log) re-fetch on it.
  const [liveTick, setLiveTick] = useState(0);
  const [liveConnected, setLiveConnected] = useState(false);
  const liveQueue = useRef({ types: new Set(), sites: new Set(), timer: null });
  const dbRef = useRef(dbState);
  const userRef = useRef(currentUser);
  useEffect(() => { dbRef.current = dbState; }, [dbState]);
  useEffect(() => { userRef.current = currentUser; }, [currentUser]);

  const flushLive = useCallback(async () => {
    const q = liveQueue.current;
    const types = q.types;
    const sites = q.sites;
    q.types = new Set(); q.sites = new Set(); q.timer = null;
    const user = userRef.current;
    if (!user) return;

    if (types.has('setup')) {
      await refreshDbState();
      setLiveTick(t => t + 1);
      return;
    }
    const jobs = [];
    if (types.has('sale') || types.has('stock')) jobs.push(_refreshStock());
    if (types.has('sale') || types.has('cash')) jobs.push(_refreshWalletsAndCollections());
    await Promise.all(jobs);

    // Only make pages re-fetch when the change is at a site this user can see
    const mySites = GLOBAL_ROLES.includes(user.role)
      ? null
      : new Set((dbRef.current.userSites || []).filter(us => us.userId === user.id).map(us => us.siteId));
    const touchesMe = mySites === null || sites.has('*') || [...sites].some(id => mySites.has(id));
    if (touchesMe) setLiveTick(t => t + 1);
  }, [refreshDbState, _refreshStock, _refreshWalletsAndCollections]);

  const queueLive = useCallback((payload) => {
    const q = liveQueue.current;
    q.types.add(payload?.type || 'setup');
    q.sites.add(payload?.site_id || '*');
    if (!q.timer) q.timer = setTimeout(flushLive, 800);
  }, [flushLive]);

  useEffect(() => {
    if (!currentUser) return undefined;
    let wasDisconnected = false;
    const channel = supabase
      .channel('couponos-live', { config: { private: false, broadcast: { self: false } } })
      .on('broadcast', { event: 'change' }, (msg) => queueLive(msg?.payload))
      .subscribe((status) => {
        if (status === 'SUBSCRIBED') {
          setLiveConnected(true);
          // Missed signals while offline → catch up once
          if (wasDisconnected) queueLive({ type: 'setup' });
          wasDisconnected = false;
        } else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT' || status === 'CLOSED') {
          setLiveConnected(false);
          wasDisconnected = true;
        }
      });

    // Tab was in the background for a while (phone locked, other tab) → catch up
    let hiddenAt = 0;
    const onVisibility = () => {
      if (document.visibilityState === 'hidden') { hiddenAt = Date.now(); return; }
      if (hiddenAt && Date.now() - hiddenAt > 30000) queueLive({ type: 'sale', site_id: null });
      hiddenAt = 0;
    };
    document.addEventListener('visibilitychange', onVisibility);

    return () => {
      document.removeEventListener('visibilitychange', onVisibility);
      supabase.removeChannel(channel);
      setLiveConnected(false);
      const q = liveQueue.current;
      if (q.timer) { clearTimeout(q.timer); q.timer = null; }
      q.types.clear(); q.sites.clear();
    };
  }, [currentUser, queueLive]);

  // Theme
  useEffect(() => {
    const savedTheme = localStorage.getItem('coupon_theme') || 'light';
    setTheme(savedTheme);
    document.documentElement.setAttribute('data-theme', savedTheme);
  }, []);

  const toggleTheme = () => {
    const next = theme === 'light' ? 'dark' : 'light';
    setTheme(next);
    localStorage.setItem('coupon_theme', next);
    document.documentElement.setAttribute('data-theme', next);
  };

  // Notifications
  useEffect(() => {
    if (!currentUser) { setNotifications([]); return; }

    const role = currentUser.role;
    const threshold = dbState.settings?.lowStockThreshold || 5;

    // ── 1. Low-stock alerts (site + profile scoped) ──────────────────────────
    // Determine which sites this user cares about
    const userSiteIds = GLOBAL_ROLES.includes(role)
      ? dbState.sites.map(s => s.id)
      : (dbState.userSites || []).filter(us => us.userId === currentUser.id).map(us => us.siteId);

    const lowStockAlerts = [];
    // Only check sites relevant to this user; only flag the specific profile that is low
    userSiteIds.forEach(siteId => {
      const site = dbState.sites.find(s => s.id === siteId);
      if (!site) return;
      dbState.couponProfiles.forEach(prof => {
        const siteAssignedCount = stockCounts.filter(
          c => c.profileId === prof.id && c.siteId === siteId && (c.status === 'Assigned' || c.status === 'Available')
        ).reduce((sum, sc) => sum + sc.count, 0);
        if (siteAssignedCount > 0 && siteAssignedCount < threshold) {
          lowStockAlerts.push({
            id: `warn-${siteId}-${prof.id}`,
            timestamp: new Date().toISOString(),
            type: 'WARNING',
            message: `Low stock: ${prof.name} at ${site.name} has only ${siteAssignedCount} unit(s) left.`,
            icon: 'fa-triangle-exclamation',
            color: 'var(--yellow)',
            bg: 'var(--yellow-light)',
          });
        }
      });
    });

    // ── 1b. Subscription expiry alerts (site scoped) ─────────────────────────
    const subscriptionAlerts = [];
    userSiteIds.forEach(siteId => {
      const site = dbState.sites.find(s => s.id === siteId);
      if (!site || !site.subscriptionExpiry) return;
      const msLeft = new Date(site.subscriptionExpiry).getTime() - Date.now();
      if (msLeft <= 0) {
        subscriptionAlerts.push({
          id: `sub-expired-${siteId}`,
          timestamp: new Date().toISOString(),
          type: 'WARNING',
          message: `Subscription expired for ${site.name}. Coupon sales and imports are paused until an Admin renews it.`,
          icon: 'fa-triangle-exclamation',
          color: 'var(--red)',
          bg: 'var(--red-light)',
        });
      } else if (msLeft <= 3 * 24 * 60 * 60 * 1000) {
        const daysLeft = Math.max(1, Math.ceil(msLeft / (24 * 60 * 60 * 1000)));
        subscriptionAlerts.push({
          id: `sub-expiring-${siteId}`,
          timestamp: new Date().toISOString(),
          type: 'WARNING',
          message: `Subscription for ${site.name} renews/expires in ${daysLeft} day${daysLeft === 1 ? '' : 's'}.`,
          icon: 'fa-triangle-exclamation',
          color: 'var(--yellow)',
          bg: 'var(--yellow-light)',
        });
      }
    });

    // ── 2. Recent activity logs — role-scoped, no LOGIN/LOGOUT/SALE events ───
    // Which roles' actions are visible to each role:
    //   Staff        → own logs only
    //   Super Staff  → Staff + own
    //   Manager      → Staff + Super Staff + own
    //   Owner        → Manager + Accountant + own
    //   Accountant   → own logs only
    //   Admin        → everyone (except LOGIN/LOGOUT/SALE)
    const getVisibleRoles = () => {
      switch (role) {
        case 'Admin':    return null; // null = all roles
        case 'Owner':    return ['Owner', 'Manager', 'Accountant'];
        case 'Manager':  return ['Manager', 'Staff', 'Super Staff'];
        case 'Super Staff': return ['Super Staff', 'Staff'];
        case 'Staff':    return ['Staff'];
        case 'Accountant': return ['Accountant'];
        default:         return [role];
      }
    };

    const visibleRoles = getVisibleRoles();

    // Which user IDs share a site with the current user (site-scoping, same
    // rule as the low-stock alerts above). Only Admin bypasses this — every
    // other role must only ever see activity from people at their own sites.
    const isGlobal = GLOBAL_ROLES.includes(role);
    const visibleUserIds = isGlobal
      ? null // null = everyone
      : new Set(
          (dbState.userSites || [])
            .filter(us => userSiteIds.includes(us.siteId))
            .map(us => us.userId)
        );

    // Excluded action types
    const EXCLUDED_ACTIONS = ['LOGIN', 'LOGOUT', 'SALE', 'COUPON_SALE'];

    const filteredLogs = dbState.auditLogs
      .filter(log => {
        // Skip login/logout/sale events entirely
        if (EXCLUDED_ACTIONS.some(ex => log.action.includes(ex))) return false;
        // Always include own logs
        if (log.userId === currentUser.id) return true;
        // Role filter
        if (visibleRoles !== null) {
          const logUser = dbState.users.find(u => u.id === log.userId);
          const logUserRole = logUser?.role || '';
          if (!visibleRoles.includes(logUserRole)) return false;
        }
        // Site filter — the log's user must share a site with the current user
        if (visibleUserIds !== null && !visibleUserIds.has(log.userId)) return false;
        return true;
      })
      .slice(0, 8)
      .map(log => {
        let icon = 'fa-bell', color = 'var(--blue)', bg = 'var(--blue-light)';
        if (log.action.includes('COLLECTION')) { icon = 'fa-money-bill-transfer'; color = 'var(--purple)'; bg = 'var(--purple-light)'; }
        else if (log.action.includes('REVERSAL')) { icon = 'fa-arrow-rotate-left'; color = 'var(--red)'; bg = 'var(--red-light)'; }
        else if (log.action.includes('ASSIGN'))   { icon = 'fa-link';              color = 'var(--blue)';   bg = 'var(--blue-light)'; }
        const userObj = dbState.users.find(u => u.id === log.userId);
        return {
          id: log.id,
          timestamp: log.timestamp,
          type: 'LOG',
          message: `${userObj ? userObj.name : log.userId}: ${log.details}`,
          icon, color, bg,
        };
      });

    setNotifications([...subscriptionAlerts, ...lowStockAlerts, ...filteredLogs]);
  }, [dbState, currentUser, stockCounts]);

  // Telegram low-stock alerts are decided by the database at the moment of a
  // sale (exactly once per crossing) and sent by the device that made the sale.
  // Previously EVERY open browser sent its own copy.
  const sendTelegramAlert = (sale) => {
    const webhookUrl = dbState.settings?.telegramWebhookUrl;
    if (!webhookUrl || !sale?.lowStockAlert) return;
    const text = sale.lowStockAlert === 'zero'
      ? `🚨 *Out of Stock!*\n\n📍 Site: *${sale.siteName}*\n📦 Profile: *${sale.profileName}*\n🎟 Remaining: *0 coupons*\n\nStock is completely empty. Please add coupons immediately.`
      : `⚠️ *Low Coupon Stock Alert*\n\n📍 Site: *${sale.siteName}*\n📦 Profile: *${sale.profileName}*\n🎟 Remaining: *${sale.remaining} coupon${sale.remaining === 1 ? '' : 's'}*\n\nStock is below the threshold of ${sale.threshold}. Please add more coupons soon.`;
    const url = `${webhookUrl}${webhookUrl.includes('?') ? '&' : '?'}text=${encodeURIComponent(text)}&parse_mode=Markdown`;
    fetch(url).catch(() => {});
  };

  const getAccessibleSites = () => {
    if (!currentUser) return [];
    if (GLOBAL_ROLES.includes(currentUser.role)) return dbState.sites;
    const assignedIds = dbState.userSites.filter(us => us.userId === currentUser.id).map(us => us.siteId);
    return dbState.sites.filter(s => assignedIds.includes(s.id));
  };

  // ── Auth ──────────────────────────────────────────────────────────────────
  const loginUser = async (username, password) => {
    let res;
    try {
      res = await mockDb.login(username, password);
    } catch (e) {
      return { success: false, error: e.message };
    }
    if (res.success) {
      const user = res.user;
      // Load fresh DB data BEFORE setting currentUser so the app
      // never renders the main layout with an empty db state
      const freshDb = await refreshDbState();
      if (!freshDb) return { success: false, error: 'Could not load data. Try again.' };

      // Set correct site selection for this role before showing the UI
      if (GLOBAL_ROLES.includes(user.role)) {
        setSelectedSiteId('all');
      } else {
        const assignedSites = ((freshDb || EMPTY_DB).userSites || [])
          .filter(us => us.userId === user.id)
          .map(us => us.siteId);
        setSelectedSiteId(assignedSites.length > 0 ? assignedSites[0] : 'none');
      }

      setCurrentUser(user);
      return { success: true };
    }
    return { success: false, error: res.error || 'Invalid username or password' };
  };

  const logoutUser = async () => {
    if (currentUser) {
      await mockDb.logout();
      setCurrentUser(null);
      setDbState(EMPTY_DB);
      setSelectedSiteId('all');
      // No DB refresh on logout — there is no one to show the data to.
      // The next login already calls refreshDbState() as its first step.
    }
  };

  // ── Wrappers ──────────────────────────────────────────────────────────────
  // requestId: one id per sale attempt — a double-click, retry or slow network
  // can never sell two coupons for it. allowRepeat: seller confirmed a second
  // sale of the same package to the same phone number within 3 minutes.
  const sellCoupon = async (siteId, profileId, customerName, customerPhone, remarks, isFree = false, requestId, allowRepeat = false) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.sellCoupon(siteId, profileId, customerName, customerPhone, remarks, isFree, requestId, allowRepeat);
      // Refresh wallets + stock in background — UI uses optimistic pendingSale so user sees result immediately
      _refreshWalletsAndStock();
      sendTelegramAlert(result);
      showToast(isFree ? 'Free coupon issued successfully!' : 'Coupon sold successfully!');
      return result;
    } catch (e) {
      // The repeat-number question is handled by the Sales page itself
      if (!e.repeatSale) showToast(`Error: ${e.message}`);
      throw e;
    }
  };

  const deleteUser = async (userId) => {
    if (!currentUser) return;
    try {
      const r = await mockDb.deleteUser(userId, currentUser.id);
      _refreshUsersAndWallets();
      showToast(r.disabled ? 'User has sales/cash history, so the account was disabled instead of deleted' : 'User deleted');
    }
    catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const resetUserPassword = async (userId, newPassword) => {
    if (!currentUser) return false;
    try { await mockDb.resetUserPassword(userId, newPassword); showToast('Password changed. The user must log in again.'); return true; }
    catch (e) { showToast(`Error: ${e.message}`); return false; }
  };

  const unlinkUserFromSite = async (userId, siteId) => {
    if (!currentUser) return;
    try { await mockDb.unlinkUserFromSite(userId, siteId, currentUser.id); _refreshUserSites(); showToast('User unlinked'); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const linkUserToSite = async (userId, siteId) => {
    if (!currentUser) return;
    try { await mockDb.linkUserToSite(userId, siteId, currentUser.id); _refreshUserSites(); showToast('User linked to site'); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const updateSitePrice = async (siteId, profileId, salePrice, costPrice) => {
    if (!currentUser) return;
    try { await mockDb.updateSitePrice(siteId, profileId, salePrice, costPrice, currentUser.id); _refreshSitePrices(); showToast('Price updated!'); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const assignProfileToSite = async (siteId, profileId) => {
    if (!currentUser) return;
    try { await mockDb.assignProfileToSite(siteId, profileId, currentUser.id); _refreshSitePrices(); showToast('Profile assigned to site'); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const unassignProfileFromSite = async (siteId, profileId) => {
    if (!currentUser) return;
    try { await mockDb.unassignProfileFromSite(siteId, profileId, currentUser.id); _refreshSitePrices(); showToast('Profile removed from site'); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const collectCashFromStaff = async (collectedFromUserId, amount, siteId, remarks, requestId) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.collectCashFromStaff(currentUser.id, collectedFromUserId, amount, siteId, remarks, requestId);
      _refreshWalletsAndCollections(); showToast(`Collected ${amount} AED!`); return result;
    } catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const collectCashFromSuperStaff = async (collectedFromUserId, splits, remarks, requestId) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.collectCashFromSuperStaff(currentUser.id, collectedFromUserId, splits, remarks, requestId);
      _refreshWalletsAndCollections(); showToast('Collection done!'); return result;
    } catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const collectCashFromManager = async (collectedFromUserId, amount, siteId, remarks, requestId) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.collectCashFromManager(currentUser.id, collectedFromUserId, amount, siteId, remarks, requestId);
      _refreshWalletsAndCollections(); showToast(`Collected ${amount} AED!`); return result;
    } catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const collectCashFromOwner = async (collectedFromUserId, amount, siteId, remarks, requestId) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.collectCashFromOwner(currentUser.id, collectedFromUserId, amount, siteId, remarks, requestId);
      _refreshWalletsAndCollections(); showToast(`Collected ${amount} AED!`); return result;
    } catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const reverseTransaction = async (transactionId, reason) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.reverseTransaction(transactionId, currentUser.id, reason);
      _refreshWalletsAndTx(); showToast('Transaction reversed!'); return result;
    } catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const importCoupons = async (csvLines, siteId = null) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.importCoupons(csvLines, currentUser.id, siteId);
      _refreshStock();
      showToast(`Imported ${result.count} coupons${result.errors.length ? ' with warnings' : ' successfully'}.`);
      return result;
    } catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const addSite = async (name, location) => {
    if (!currentUser) return;
    try { await mockDb.addSite(name, location, currentUser.id); _refreshSitesAndUserSites(); showToast(`Site ${name} created`); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const addCouponProfile = async (profile) => {
    if (!currentUser) return;
    try { await mockDb.addCouponProfile(profile, currentUser.id); _refreshProfilesAndPrices(); showToast(`Profile ${profile.name} created`); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const addUser = async (user, siteIds = []) => {
    if (!currentUser) return false;
    try { await mockDb.addUser(user, siteIds, currentUser.id); _refreshUsersAndWallets(); showToast(`User ${user.username} created`); return true; }
    catch (e) { showToast(`Error: ${e.message}`); return false; }
  };

  const deleteSite = async (siteId) => {
    if (!currentUser) return;
    try { await mockDb.deleteSite(siteId, currentUser.id); _refreshSitesAndUserSites(); showToast('Site deleted'); }
    catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const deleteCouponProfile = async (profileId) => {
    if (!currentUser) return;
    try { await mockDb.deleteCouponProfile(profileId, currentUser.id); _refreshProfilesAndPrices(); showToast('Profile deleted'); }
    catch (e) { showToast(`Error: ${e.message}`); throw e; }
  };

  const deleteCoupon = async (couponId) => {
    if (!currentUser) return;
    try { await mockDb.deleteCoupon(couponId, currentUser.id); _refreshStock(); showToast('Coupon deleted'); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const bulkDeleteCoupons = async (couponIds) => {
    if (!currentUser) return;
    try {
      const result = await mockDb.bulkDeleteCoupons(couponIds, currentUser.id);
      _refreshStock();
      showToast(`Deleted ${result.count} coupons${result.skippedSold ? ` (${result.skippedSold} sold coupons kept for records)` : ''}`);
      return result;
    } catch (e) { showToast(`Error: ${e.message}`); }
  };

  const walletAdjustment = async (walletId, amount, remarks) => {
    if (!currentUser) return;
    try { await mockDb.walletAdjustment(walletId, amount, remarks, currentUser.id); _refreshWalletsAndTx(); showToast(`Wallet adjusted by ${amount} AED!`); }
    catch (e) { showToast(`Error: ${e.message}`); }
  };

  const updateSettings = async (settings) => {
    try {
      await mockDb.updateSettings(settings, currentUser?.id || 'admin');
      _refreshSettings();
      showToast('Settings saved');
    } catch (e) { showToast(`Error: ${e.message}`); }
  };

  const updateSiteSmsEnabled = async (siteId, enabled) => {
    if (!currentUser) return;
    try {
      await mockDb.updateSiteSmsEnabled(siteId, enabled, currentUser.id);
      _refreshSites();
      showToast(`SMS ${enabled ? 'enabled' : 'disabled'} for site`);
    } catch (e) { showToast(`Error: ${e.message}`); }
  };

  // expiryIso = ISO timestamp string, or null to clear (lifetime access)
  const updateSiteSubscription = async (siteId, expiryIso) => {
    if (!currentUser) return;
    try {
      await mockDb.updateSiteSubscription(siteId, expiryIso, currentUser.id);
      _refreshSites();
      showToast(expiryIso ? 'Subscription updated' : 'Subscription expiry cleared');
    } catch (e) { showToast(`Error: ${e.message}`); }
  };

  // A site with no expiry set never expires (legacy sites keep working).
  const isSiteActive = (site) => {
    if (!site || !site.subscriptionExpiry) return true;
    return new Date(site.subscriptionExpiry).getTime() > Date.now();
  };

  const resetDatabase = async () => {
    try {
      await mockDb.resetDb();
      await mockDb.logout();
      setCurrentUser(null);
      setDbState(EMPTY_DB);
      showToast('Database reset successfully');
    } catch (e) { showToast(`Error resetting database: ${e.message}`); throw e; }
  };

  // Stable reference: pages only re-fetch when their own inputs or liveTick change
  const getCouponHistory = useCallback((couponId) => mockDb.getCouponHistory(couponId), []);

  // ── Scalable coupon access ───────────────────────────────────────────────
  // Use these instead of `db.coupons` for any page that searches/filters/
  // paginates coupons. They ask Postgres to do the filtering and only ever
  // return one page of rows — safe even if the coupons table has millions
  // of rows, unlike db.coupons which is capped and fully loaded up front.
  // Stable reference: pages only re-fetch when their own inputs or liveTick change
  const getCouponsPage = useCallback((opts) => mockDb.getCouponsPage(opts), []);

  // Stable reference: pages only re-fetch when their own inputs or liveTick change
  const getCouponsSummary = useCallback((opts) => mockDb.getCouponsSummary(opts), []);

  // Stable reference: pages only re-fetch when their own inputs or liveTick change
  const getStockCounts = useCallback(() => mockDb.getStockCounts(), []);

  // Stable reference: pages only re-fetch when their own inputs or liveTick change
  const getSalesAnalyticsData = useCallback((opts) => mockDb.getSalesAnalyticsData(opts), []);

  // Stable reference: pages only re-fetch when their own inputs or liveTick change
  const getSalesDaily = useCallback((opts) => mockDb.getSalesDaily(opts), []);

  // Memoized so consumers only re-render when a value they actually use
  // changes, instead of on every render of AppProvider (e.g. a toast firing
  // or the search box being typed into was previously re-rendering every
  // screen in the app, because a brand-new object was passed to the
  // Provider on every single render).
  const contextValue = useMemo(() => ({
    db: dbState, stockCounts, currentUser, appLoading: loading, refreshDbState, loginUser, logoutUser,
    selectedSiteId, setSelectedSiteId, getAccessibleSites,
    searchQuery, setSearchQuery, theme, toggleTheme,
    notifications, unreadNotifications, setUnreadNotifications,
    toastMessage, showToast,
    sellCoupon, updateSitePrice, assignProfileToSite, unassignProfileFromSite,
    collectCashFromStaff, collectCashFromSuperStaff,
    collectCashFromManager, collectCashFromOwner,
    reverseTransaction, importCoupons, addSite, addCouponProfile, addUser,
    deleteUser, unlinkUserFromSite, linkUserToSite, deleteSite, deleteCoupon,
    deleteCouponProfile, bulkDeleteCoupons, getCouponHistory,
    getCouponsPage, getCouponsSummary, getStockCounts, getSalesAnalyticsData, getSalesDaily, resetUserPassword,
    walletAdjustment, updateSettings, updateSiteSmsEnabled, updateSiteSubscription, isSiteActive, resetDatabase,
    liveTick, liveConnected,
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }), [
    dbState, stockCounts, currentUser, loading, selectedSiteId, searchQuery, theme,
    notifications, unreadNotifications, toastMessage, liveTick, liveConnected,
  ]);

  return (
    <AppContext.Provider value={contextValue}>
      {children}
    </AppContext.Provider>
  );
};

export const useApp = () => useContext(AppContext);
