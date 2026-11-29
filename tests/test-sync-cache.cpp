#include <algorithm>
#include <filesystem>
#include <fstream>
#include <iostream>
#include "../src/sync_projection.hpp"

namespace fs=std::filesystem;
using List=std::vector<std::string>;
static unsigned checks=0;
static void require(bool value,const char*message){checks++;if(!value)throw std::runtime_error(message);}
static std::set<std::string> canonical(const List&list){return {list.begin(),list.end()};}
struct MockFile {
  sdb_auto::FileSignature signature{1,1,true};
  List values;
  unsigned reads=0,metadata=0;
  bool fail=false,changeDuringRead=false;
  sdb_auto::FileSignature stat(){metadata++;return signature;}
  List read(){reads++;if(fail)throw std::runtime_error("mock read failed");if(changeDuringRead){signature.modified++;changeDuringRead=false;}return values;}
  void refresh(sdb_auto::ExclusionFile&cache){cache.refresh([&]{return stat();},[&]{return read();});}
};
static void cacheTests(){
  sdb_auto::SyncProjection cache;
  MockFile base,live;base.values={"1.1.1.1/32","8.8.8.8/32","9.9.9.9/32"};live.values={"8.8.8.8/32"};
  List history{"1.1.1.1/32","8.8.8.8/32"},active{"8.8.8.8/32"};const auto protect=canonical({"1.1.1.1/32"});unsigned builds=0,normalizations=0;
  auto update=[&]() -> const List& {
    base.refresh(cache.base);live.refresh(cache.live);
    return cache.update(history,active,[&](const List&a,const List&b){builds++;auto owned=canonical(history);auto out=canonical(active);for(auto&list:{a,b})for(auto&item:list)if(!owned.count(item)||protect.count(item))out.insert(item);return List(out.begin(),out.end());},[&](const List&value){normalizations++;return canonical(value);});
  };
  update();require(base.reads+live.reads==2&&builds==1&&normalizations==1,"Initial cache did not load exactly two files");
  for(int i=0;i<120;i++)update();
  require(base.reads+live.reads==2&&builds==1&&normalizations==1,"Unchanged polls reread files or rebuilt exclusion sets");
  require(cache.targetSet==canonical({"1.1.1.1/32","8.8.8.8/32","9.9.9.9/32"}),"Protected baseline or unrelated exclusions were lost");
  base.values.push_back("4.2.2.2/32");base.signature.modified++;update();
  require(base.reads+live.reads==3&&builds==2&&cache.targetSet.count("4.2.2.2/32"),"External user exclusion was not detected");
  base.signature.modified++;update();
  require(base.reads+live.reads==4&&builds==2,"Unrelated file edits rebuilt an unchanged projection");
  base.values.push_back("208.67.222.222/32");base.signature.size++;update();
  require(base.reads+live.reads==5&&builds==3&&cache.targetSet.count("208.67.222.222/32"),"Same-timestamp size change was missed");
  history.push_back("4.4.4.4/32");active.push_back("4.4.4.4/32");update();
  require(base.reads+live.reads==5&&builds==4&&cache.targetSet.count("4.4.4.4/32"),"New active address reread files or missed projection rebuild");
  active={"4.4.4.4/32"};update();
  require(base.reads+live.reads==5&&builds==5&&!cache.targetSet.count("8.8.8.8/32")&&cache.targetSet.count("1.1.1.1/32"),"Expiry did not remove owned addresses while preserving baseline");
  history.push_back("9.9.9.9/32");update();
  require(builds==6&&!cache.targetSet.count("9.9.9.9/32"),"Ownership history change was not observed");
  auto version=cache.live.revision();live.signature.modified++;live.values.push_back("8.8.4.4/32");live.changeDuringRead=true;bool raced=false;try{update();}catch(const std::exception&){raced=true;}
  require(raced&&cache.live.revision()==version&&!cache.targetSet.count("8.8.4.4/32"),"A file changed during reading polluted the cache");
  update();require(cache.targetSet.count("8.8.4.4/32")&&builds==7,"A stable retry did not recover a concurrent edit");
  version=cache.live.revision();live.signature.modified++;live.fail=true;bool failed=false;try{update();}catch(const std::exception&){failed=true;}
  require(failed&&cache.live.revision()==version,"Read failure polluted the cache");live.fail=false;update();require(cache.live.revision()==version&&builds==7,"Read failure recovery rebuilt an unchanged list");
  live.signature.valid=false;failed=false;try{update();}catch(const std::exception&){failed=true;}require(failed,"Unreadable file was treated as cached success");live.signature.valid=true;
  // Persist can seed only content it already verified. The next poll must see
  // external changes occurring after that verified snapshot.
  sdb_auto::ExclusionFile seeded;MockFile persisted;persisted.values={"1.0.0.1/32"};seeded.seed(persisted.signature,persisted.values);persisted.refresh(seeded);require(persisted.reads==0,"Verified persist seed caused a redundant full read");persisted.values.push_back("9.9.9.10/32");persisted.signature.modified++;persisted.refresh(seeded);require(persisted.reads==1&&seeded.list()==persisted.values,"Edit after persist seed was missed");
  sdb_auto::CanonicalList core;unsigned coreBuilds=0;auto normalizer=[&](const List&values){coreBuilds++;return canonical(values);};List current=cache.target;
  core.get(current,normalizer);for(int i=0;i<120;i++)core.get(current,normalizer);require(coreBuilds==1&&core.get(current,normalizer)==cache.targetSet,"Unchanged core exclusions rebuilt canonical sets");current.push_back("4.2.2.1/32");require(core.get(current,normalizer)!=cache.targetSet&&coreBuilds==2,"Core-only exclusion change was missed");
  current=cache.target;require(core.get(current,normalizer)==cache.targetSet&&coreBuilds==3,"Core recovery did not restore equality");
  auto reads=base.reads+live.reads;auto previousBuilds=builds;update();require(base.reads+live.reads==reads&&builds==previousBuilds,"Policy-only reevaluation required a projection rebuild");
  std::cout<<"mock_stable_polls=120 yaml_reads=2 projection_builds=1 target_canonicalizations=1 core_canonicalizations_per_120_stable_polls=1\n";
}
static sdb_auto::FileSignature signature(const fs::path&file){std::error_code error;auto time=fs::last_write_time(file,error);if(error)return {};auto size=fs::file_size(file,error);if(error)return {};return {static_cast<std::uint64_t>(time.time_since_epoch().count()),size,true};}
static void fileTests(const fs::path&root){
  fs::create_directories(root);auto file=root/"sync-cache-fixture.txt";if(fs::exists(file))throw std::runtime_error("Refusing to replace existing cache test fixture");
  struct Cleanup{fs::path file;~Cleanup(){std::error_code error;fs::remove(file,error);}}cleanup{file};
  auto write=[&](const std::string&value){std::ofstream output(file,std::ios::binary|std::ios::trunc);if(!output||!output.write(value.data(),value.size()))throw std::runtime_error("Cannot write cache fixture");};
  write("1.1.1.1/32\n");sdb_auto::ExclusionFile cache;unsigned reads=0;auto refresh=[&]{cache.refresh([&]{return signature(file);},[&]{reads++;std::ifstream input(file);if(!input)throw std::runtime_error("Cannot read cache fixture");List values;std::string line;while(std::getline(input,line))values.push_back(line);return values;});};
  refresh();for(int i=0;i<120;i++)refresh();require(reads==1&&cache.list()==List{"1.1.1.1/32"},"Real stable metadata failed to suppress full reads");
  auto time=fs::last_write_time(file);write("1.1.1.1/32\n8.8.8.8/32\n");fs::last_write_time(file,time);refresh();require(reads==2&&cache.list().size()==2,"Actual size-only filesystem edit was missed");
  fs::remove(file);bool failed=false;try{refresh();}catch(const std::exception&){failed=true;}require(failed,"Deleted fixture produced cached success");
  write("9.9.9.9/32\n");refresh();require(reads==3&&cache.list()==List{"9.9.9.9/32"},"Recreated file did not refresh its exclusion list");
  std::cout<<"actual_stable_polls=120 full_reads=1 same_timestamp_size_edit_detected=true\n";
}
int main(int argc,char**argv){try{if(argc!=2)throw std::runtime_error("Pass an isolated writable test directory");cacheTests();fileTests(fs::path(argv[1]));std::cout<<"PASS checks="<<checks<<"\n";return 0;}catch(const std::exception&e){std::cerr<<"FAIL "<<e.what()<<"\n";return 1;}}
