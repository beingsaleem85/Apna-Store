import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { cleanReason, corsHeaders, isUuid, json } from "../_shared/http.ts";

serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response(null, { status: 204, headers: corsHeaders(req) });
  }
  if (req.method !== 'POST') {
    return json(req, 405, { error: 'Method not allowed' });
  }

  try {
    const authHeader = req.headers.get('Authorization');
    if (!authHeader) {
      return json(req, 401, { error: 'Missing Authorization header' });
    }

    const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? '';
    const supabaseAnonKey = Deno.env.get('SUPABASE_ANON_KEY') ?? '';
    const supabaseServiceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';

    // Caller client: the RPCs below enforce RBAC with the caller's own JWT.
    const supabaseClient = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authHeader } },
    });

    const { data: { user }, error: authError } = await supabaseClient.auth.getUser();
    if (authError || !user) {
      return json(req, 401, { error: 'Unauthorized: Invalid caller session' });
    }

    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return json(req, 400, { error: 'Invalid JSON body' });
    }

    const userId = body.user_id;
    const action = body.action ?? 'deactivate';
    if (!isUuid(userId)) {
      return json(req, 400, { error: 'user_id must be a valid UUID' });
    }
    if (action !== 'deactivate' && action !== 'reactivate') {
      return json(req, 400, { error: "action must be 'deactivate' or 'reactivate'" });
    }

    const isBan = action === 'deactivate';
    const rpcName = isBan ? 'deactivate_user_account' : 'admin_reactivate_user_account';
    const reason = cleanReason(
      body.reason,
      isBan ? 'Deactivated by administrative authority' : 'Reactivated by administrative authority',
    );

    const { data: rpcData, error: rpcError } = await supabaseClient.rpc(rpcName, {
      p_user_id: userId,
      p_reason: reason,
    });
    if (rpcError) {
      console.error(`${rpcName} rejected`, rpcError.code, rpcError.message);
      return json(req, 403, { error: 'Request denied or invalid.' });
    }

    // Service role client: sync the ban state in auth.users only after the RPC succeeded.
    const supabaseAdmin = createClient(supabaseUrl, supabaseServiceKey);
    const { error: adminError } = await supabaseAdmin.auth.admin.updateUserById(userId, {
      ban_duration: isBan ? '876000h' : 'none',
    });

    if (adminError) {
      console.error('Auth ban sync failed', adminError.message);
      // Roll back the database state so DB and auth never disagree.
      await supabaseClient.rpc(isBan ? 'admin_reactivate_user_account' : 'deactivate_user_account', {
        p_user_id: userId,
        p_reason: 'Automatic rollback: auth ban sync failed',
      });
      return json(req, 502, {
        error: 'Failed to synchronize authentication ban state. Database state was rolled back.',
      });
    }

    return json(req, 200, {
      success: true,
      action: isBan ? 'deactivated_and_banned' : 'reactivated_and_unbanned',
      user_id: userId,
      rpcData,
    });
  } catch (err) {
    console.error('deactivate-user failed', err);
    return json(req, 500, { error: 'Internal Server Error' });
  }
});
