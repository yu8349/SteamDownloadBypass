#pragma once

#include <cstdint>
#include <set>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

// Cache only exclusion lists, never complete YAML documents. Every use still
// samples file metadata; the GUI helper independently rereads before Save.
namespace sdb_auto {
struct FileSignature {
  std::uint64_t modified=0,size=0;
  bool valid=false;
  bool operator==(const FileSignature&other)const{return modified==other.modified&&size==other.size&&valid==other.valid;}
  bool operator!=(const FileSignature&other)const{return !(*this==other);}
};
class ExclusionFile {
  FileSignature signature;
  std::vector<std::string> values;
  bool known=false;
  std::uint64_t generation=0;
public:
  const std::vector<std::string>& list()const{return values;}
  std::uint64_t revision()const{return generation;}
  void seed(const FileSignature&observed,std::vector<std::string> next){
    if(!observed.valid)throw std::runtime_error("Cannot cache unreadable exclusion configuration");
    if(!known||next!=values)generation++;
    values=std::move(next);signature=observed;known=true;
  }
  template<class Metadata,class Read> void refresh(Metadata metadata,Read read){
    auto before=metadata();
    if(!before.valid)throw std::runtime_error("Cannot inspect exclusion configuration");
    if(known&&before==signature)return;
    auto next=read();
    if(metadata()!=before)throw std::runtime_error("Exclusion configuration edited concurrently; retrying next cycle");
    seed(before,std::move(next));
  }
};
class SyncProjection {
  bool known=false;
  std::uint64_t baseRevision=0,liveRevision=0;
  std::vector<std::string> lastHistory,lastActive;
public:
  ExclusionFile base,live;
  std::vector<std::string> target;
  std::set<std::string> targetSet;
  template<class Build,class Canonicalize> const std::vector<std::string>& update(const std::vector<std::string>&history,const std::vector<std::string>&active,Build build,Canonicalize canonicalize){
    if(!known||baseRevision!=base.revision()||liveRevision!=live.revision()||history!=lastHistory||active!=lastActive){
      auto next=build(base.list(),live.list());auto nextSet=canonicalize(next);
      target=std::move(next);targetSet=std::move(nextSet);lastHistory=history;lastActive=active;baseRevision=base.revision();liveRevision=live.revision();known=true;
    }
    return target;
  }
};
class CanonicalList {
  bool known=false;
  std::vector<std::string> last;
  std::set<std::string> normalized;
public:
  template<class Canonicalize> const std::set<std::string>& get(const std::vector<std::string>&next,Canonicalize canonicalize){
    if(!known||next!=last){auto result=canonicalize(next);last=next;normalized=std::move(result);known=true;}
    return normalized;
  }
};
}
