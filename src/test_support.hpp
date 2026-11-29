#pragma once
#ifndef SDB_TEST_BUILD
#error Test support is not part of the production build.
#endif

struct FakeNet:Net{std::map<ULONG,Iface> ifs;std::vector<MIB_IPFORWARD_ROW2> rows;std::map<ULONG,Iface> interfaces()override{return ifs;}std::vector<MIB_IPFORWARD_ROW2> routes()override{return rows;}void create(MIB_IPFORWARD_ROW2 r)override{rows.push_back(r);}void update(MIB_IPFORWARD_ROW2 r)override{for(auto&v:rows)if(routeId(v)==routeId(r)){v=r;return;}throw std::runtime_error("Mock route not found");}void remove(MIB_IPFORWARD_ROW2 r)override{rows.erase(std::remove_if(rows.begin(),rows.end(),[&](auto&v){return routeId(v)==routeId(r);}),rows.end());}std::optional<MIB_IPFORWARD_ROW2> best(const std::string&ip)override{std::optional<MIB_IPFORWARD_ROW2> out;for(auto&r:rows)if(prefix(r)==ip+"/32"||r.DestinationPrefix.PrefixLength==0)if(!out||r.DestinationPrefix.PrefixLength>out->DestinationPrefix.PrefixLength||(r.DestinationPrefix.PrefixLength==out->DestinationPrefix.PrefixLength&&r.Metric+ifs[r.InterfaceIndex].metric<out->Metric+ifs[out->InterfaceIndex].metric))out=r;return out;}};
static void require(bool ok,const char*msg){if(!ok)throw std::runtime_error(msg);}
