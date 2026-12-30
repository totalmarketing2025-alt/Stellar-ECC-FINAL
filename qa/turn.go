// Temporary loopback-only test relay for the hosted Windows + Android pair.
// The only permissible peer addresses are the runner's own relay allocations.
package main

import (
    "crypto/rand"
    "encoding/hex"
    "encoding/json"
    "net"
    "os"
    "time"
    "github.com/pion/turn/v4"
)

func main() {
    if os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" {
        os.Exit(2)
    }
    var bind net.IP
    ips, err := net.InterfaceAddrs()
    if err != nil { os.Exit(3) }
    for _, addr := range ips {
        network, ok := addr.(*net.IPNet)
        if ok && network.IP.To4() != nil && network.IP.IsPrivate() {
            bind = network.IP.To4()
            break
        }
    }
    if bind == nil { os.Exit(4) }
    ln, err := net.Listen("tcp4", "127.0.0.1:34879")
    if err != nil { os.Exit(5) }
    buf := make([]byte, 32)
    if _, err = rand.Read(buf); err != nil { os.Exit(6) }
    password := hex.EncodeToString(buf)
    const realm, user = "test.invalid", "qa"
    key := turn.GenerateAuthKey(user,realm,password)
    srv, err := turn.NewServer(turn.ServerConfig{
        Realm:realm,
        AuthHandler:func(u, r string, _ net.Addr)([]byte,bool){
            if u == user && r == realm { return key, true }
            return nil,false
        },
        ListenerConfigs:[]turn.ListenerConfig{{
            Listener:ln,
            RelayAddressGenerator:&turn.RelayAddressGeneratorStatic{
                RelayAddress:bind, Address:bind.String(),
            },
            PermissionHandler:func(_ net.Addr,ip net.IP)bool{ return ip.Equal(bind) },
        }},
    })
    if err != nil { os.Exit(7) }
    defer srv.Close()
    cfg := map[string]any{}
    for client,host := range map[string]string{"alice":"127.0.0.1","bob":"10.0.2.2"} {
        cfg[client]=map[string]any{"iceServers":[]any{map[string]any{
            "urls":"turn:"+host+":34879?transport=tcp",
            "username":user,"credential":password,
        }},"sdpSemantics":"unified-plan","iceTransportPolicy":"relay"}
    }
    jsonData,err:=json.Marshal(cfg)
    if err!=nil || os.WriteFile("ice.tmp",jsonData,0600)!=nil || os.Rename("ice.tmp","ice.json")!=nil { os.Exit(8) }
    defer os.Remove("ice.json")
    // The launcher ends this process at teardown. Bound slow guest boots too.
    time.Sleep(15*time.Minute)
}
