import {test} from 'node:test';
import assert from 'node:assert/strict';
import {DirectoryStore} from '../src/index.js';

test('registration metadata requires internal auth and excludes tokens and keys',async()=>{
  const storage={list:async()=>new Map([['user:alice',{nickname:'alice',registeredAt:123,
    bundle:{registrationId:4,identityKey:'private'},push:{platform:'android',token:'secret'}}]])};
  const store = new DirectoryStore({storage},{RELAY_SHARED_SECRET:'test'});
  const path='https://local/v1/internal/moderation-users';
  assert.equal((await store.fetch(new Request(path))).status,401);
  const data=await (await store.fetch(new Request(path,{headers:{Authorization:'Bearer test'}}))).json();
  assert.deepEqual(data,{users:['alice'],accounts:[
    {nickname:'alice',registeredAt:123,registrationId:4,platforms:['android']}]});
  assert.deepEqual(await (await store.fetch(new Request('https://local/v1/users'))).json(),{users:['alice']});
});
