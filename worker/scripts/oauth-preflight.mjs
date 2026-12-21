import {spawnSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

// Count records without printing keys or credentials.
// Require a target instead of defaulting to production.
const args=process.argv.slice(2);
function option(name){const index=args.indexOf(name);return index<0?undefined:args[index+1];}
const config=option('--config'), database=option('--database'), namespace=option('--namespace-id');
const remote=args.includes('--remote'), local=args.includes('--local');
if(!config||!database||!namespace||remote===local)throw new Error('Supply --config, --database, --namespace-id and exactly one of --local / --remote.');
const wrangler=fileURLToPath(new URL('../node_modules/wrangler/bin/wrangler.js',import.meta.url));
const target=[remote?'--remote':'--local','--config',config];
const persist=option('--persist-to');if(persist)target.push('--persist-to',persist);
function run(command){
 const result=spawnSync(process.execPath,[wrangler,...command,...target],{encoding:'utf8',maxBuffer:16*1024*1024});
 if(result.status!==0)throw new Error('OAuth inventory command failed; no credential output has been displayed. Check the explicit target and CLI permissions.');
 try{return JSON.parse(result.stdout);}catch{throw new Error('OAuth inventory returned an unexpected format; output withheld.');}
}
const records=new Map();let cursor='';
while(true){
 const sql=`SELECT key,value IS NULL AS tombstone,expires_at,
 CASE WHEN json_valid(value) THEN json_extract(value,'$.clientId') END AS client_id
 FROM mcp_oauth_state WHERE key > '${cursor.replaceAll("'","''")}' ORDER BY key LIMIT 500`;
 const rows=run(['d1','execute',database,'--command',sql,'--json'])[0]?.results;
 if(!Array.isArray(rows))throw new Error('OAuth database inventory shape was not recognized.');
 for(const row of rows)records.set(row.key,row);
 if(records.size>100000)throw new Error('Inventory exceeds the bounded admin limit; use a dedicated migration job.');
 if(rows.length<500)break;
 cursor=rows.at(-1).key;
}
const legacy=run(['kv','key','list','--namespace-id',namespace]);
if(!Array.isArray(legacy)||legacy.length>100000)throw new Error('Legacy inventory exceeds its bounded admin limit or returned an unexpected shape.');
const now=Date.now();
const live=row=>!row.tombstone&&(row.expires_at===null||row.expires_at>now);
const clients=new Set([...records.values()].filter(row=>row.key.startsWith('client:')&&live(row)).map(row=>row.key.slice(7)));
const grants=[...records.values()].filter(row=>row.key.startsWith('grant:')&&live(row));
const references=new Set(grants.map(row=>row.client_id).filter(Boolean));
const grantCounts=new Map();
for(const grant of grants)if(grant.client_id)grantCounts.set(grant.client_id,(grantCounts.get(grant.client_id)||0)+1);
console.log(JSON.stringify({
 target:{config,database,namespace,location:remote?'remote':'local'},
 d1:{records:records.size,protectiveMarkers:[...records.values()].filter(row=>row.tombstone).length,liveClients:clients.size,liveGrants:grants.length,sharedClientReferences:[...grantCounts.values()].filter(count=>count>1).length,grantClientsMissingFromD1:[...references].filter(id=>!clients.has(id)).length},
 legacy:{records:legacy.length,missingD1Markers:legacy.filter(row=>!records.has(row.name)).length,shadowedByTombstone:legacy.filter(row=>records.get(row.name)?.tombstone).length},
 retirement:{reclamationEnabled:false,requires:['Complete and verify legacy backfill without overwriting protective markers.','Retire legacy writers and fallback in every permitted rollback version.','Keep markers through the documented rollback horizon.'],activeConnectionsExpire:false},
},null,2));
